//
//  AppState+ProfileConfig.swift
//  Conduit
//
//  A profile's settings and config: the startup reads, display
//  preferences, the main and fallback models, config writes, and the busy
//  input mode. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - A profile's settings, config and display preferences

    func sendStartupReads(profile: String, includingProfiles: Bool = true) {
        guard let bridge = dashboardTicketBridge,
              bridge.readsWithoutThePageFirst || bridge.usesNativeOAuth else { return }
        let chatList = profileSessionsPath(profile)
        startupReads.send(
            (includingProfiles ? ["/api/profiles"] : []) + [chatList, dashboardPath("/api/config", profile: profile)],
            through: bridge,
            fence: { path in self.startupReadFence(for: bridge, chatList: path == chatList) }
        )
    }

    /// What an early read must still match to be used: no write through the
    /// dashboard, chat list change or display save since it was sent.
    /// The chat list's own read also needs no listing committed since: one
    /// another load committed meanwhile is newer than the early answer.
    func startupReadFence(for bridge: DashboardTicketBridge, chatList: Bool = false) -> StartupReads.Fence {
        StartupReads.Fence(
            writes: bridge.writesSent,
            catalog: sessionCatalogCache.mutationGeneration,
            display: displayPreferencesWriteRevision,
            listings: chatList ? sessionCatalogCache.commits : 0,
            writesOut: bridge.writesOut
        )
    }

    func loadProfileDisplayPreferences() async {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return }
        let dashboardTicketBridge = owner.bridge
        let revision = displayPreferencesWriteRevision
        let zoneRevision = timeZoneWriteRevision
        displayPreferencesReadsSent &+= 1
        let read = displayPreferencesReadsSent
        do {
            let config = try await startupReads.read(
                dashboardPath("/api/config", profile: profile),
                through: dashboardTicketBridge,
                fence: startupReadFence(for: dashboardTicketBridge)
            )
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return }
            // A read sent after this one that already landed is newer.
            guard read > displayPreferencesReadCommitted else { return }
            displayPreferencesReadCommitted = read
            let display = config["display"] as? [String: Any] ?? [:]
            // A time-zone or display save that landed while this read was
            // out is newer, each for its own setting.
            if zoneRevision == timeZoneWriteRevision {
                profileTimeZoneSetting = (profile, config[ProfileTimeZone.configKey] as? String ?? "")
            }
            guard revision == displayPreferencesWriteRevision else { return }
            let preferences = ProfileDisplayPreferences(display: display)
            // Mostly what this profile last said: unchanged isn't written.
            if displayPreferences != preferences { displayPreferences = preferences }
        } catch {
            // A read cut off by a dashboard switch fails here; it must not
            // reset the next dashboard's preferences for a profile of the
            // same name.
            guard ownsDashboardRuntime(owner), profile == activeProfile,
                  read > displayPreferencesReadCommitted else { return }
            // Unread (offline, say): what this profile last said, not
            // Hermes' defaults, so thinking set to Off stays off.
            displayPreferences = storedDisplayPreferences(dashboardID: activeDashboardID, profile: profile)
                ?? ProfileDisplayPreferences()
            // A zone saved while the read was out is still the one on screen.
            if zoneRevision == timeZoneWriteRevision { profileTimeZoneSetting = nil }
        }
    }

    /// The active profile's `timezone` value, when Conduit has read it.
    var activeProfileTimeZoneSetting: String? {
        guard let setting = profileTimeZoneSetting, profilesMatch(setting.profile, activeProfile) else { return nil }
        return setting.value
    }

    func loadProfileSettings(keys: [String]) async -> [String: ProfileSettingValue] {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else {
            return keptProfileSettings(keys: keys) ?? keptDisplaySettings(keys: keys)
        }
        do {
            let config = try await readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner)
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return [:] }
            return profileSettings(in: config, keys: keys)
        } catch {
            // A read that fails after a dashboard or profile switch belongs to
            // the settings page that was left; the one on screen has no error.
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return [:] }
            // A read cancelled by leaving the page didn't fail.
            guard !UserFacingError.isCancellation(error) else { return keptProfileSettings(keys: keys) ?? keptDisplaySettings(keys: keys) }
            errorMessage = AppLocalization.string("Could not load profile settings: \(UserFacingError.message(for: error))")
            return keptProfileSettings(keys: keys) ?? keptDisplaySettings(keys: keys)
        }
    }

    /// The settings as Hermes answers now, or nil when it didn't: for a
    /// control that waits for Hermes rather than show a kept value as its
    /// answer (a provider's key order).
    func readProfileSettings(keys: [String]) async -> [String: ProfileSettingValue]? {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner(),
              let config = try? await readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner),
              ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
        return profileSettings(in: config, keys: keys)
    }

    /// What the settings pages open on before Hermes answers, and keep when
    /// it can't: the config last read, kept on the phone, with the display
    /// settings the chats follow meanwhile over it. Nil when no config is
    /// kept, so a page waits rather than show Hermes' defaults as its own.
    func keptProfileSettings(keys: [String]) -> [String: ProfileSettingValue]? {
        guard let config = keptAnswer(KeptRoute.config) else { return nil }
        return profileSettings(in: config, keys: keys)
            .merging(keptDisplaySettings(keys: keys)) { _, display in display }
    }

    private func profileSettings(in config: [String: Any], keys: [String]) -> [String: ProfileSettingValue] {
        Dictionary(uniqueKeysWithValues: keys.compactMap { key -> (String, ProfileSettingValue)? in
            if key == ReasoningDisplayMode.settingKey {
                // Worked out from two config values (ReasoningDisplayMode).
                let display = config["display"] as? [String: Any] ?? [:]
                return (key, .text(ReasoningDisplayMode(display: display).rawValue))
            }
            if key == ToolCardsOpenMode.settingKey {
                // Worked out from two config values (ToolCardsOpenMode).
                let display = config["display"] as? [String: Any] ?? [:]
                return (key, .text(ToolCardsOpenMode(display: display).rawValue))
            }
            if key == ThinkingOpenMode.configKey {
                // Read as the chats read it: unset or unknown is When I open them.
                let display = config["display"] as? [String: Any] ?? [:]
                return (key, .text(ThinkingOpenMode(configValue: display[ThinkingOpenMode.configName]).rawValue))
            }
            return profileSettingValue(in: config, key: key).map { (key, $0) }
        })
    }

    /// Unread, the display rows show what the chats follow meanwhile: the
    /// settings last read, kept on the phone. Self-improvement updates
    /// keeps only whether they show, so it reads Never show or Hermes'
    /// default.
    private func keptDisplaySettings(keys: [String]) -> [String: ProfileSettingValue] {
        let kept = displayPreferences
        var values: [String: ProfileSettingValue] = [
            ReasoningDisplayMode.settingKey: .text(kept.reasoningMode.rawValue),
            "display.tool_progress": .text(kept.showToolProgress ? "all" : "off"),
            ToolCardsOpenMode.settingKey: .text(kept.toolCardsOpenMode.rawValue),
            ThinkingOpenMode.configKey: .text(kept.openThinking.rawValue),
        ]
        if !kept.showReviews { values["display.memory_notifications"] = .text("off") }
        return values.filter { keys.contains($0.key) }
    }

    func loadProfileConfigOptions() async -> ProfileConfigOptions {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return keptProfileConfigOptions() ?? ProfileConfigOptions() }
        do {
            async let configRequest = readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner)
            async let pluginsRequest = readKeepingAnswer(KeptRoute.pluginsHub, profile: profile, owner: owner)
            let (config, plugins) = try await (configRequest, pluginsRequest)
            guard profile == activeProfile else { return ProfileConfigOptions() }
            return Self.profileConfigOptions(config: config, plugins: plugins)
        } catch {
            // Options are supplementary; retain safe built-ins when an older
            // dashboard does not expose its plugin hub.
            return keptProfileConfigOptions() ?? ProfileConfigOptions()
        }
    }

    /// The choices last read, from the answers kept on the phone, or nil
    /// when they aren't kept.
    func keptProfileConfigOptions() -> ProfileConfigOptions? {
        guard let config = keptAnswer(KeptRoute.config), let plugins = keptAnswer(KeptRoute.pluginsHub) else { return nil }
        return Self.profileConfigOptions(config: config, plugins: plugins)
    }

    static func profileConfigOptions(config: [String: Any], plugins: [String: Any]) -> ProfileConfigOptions {
        var result = ProfileConfigOptions()
        if let personalities = ((config["agent"] as? [String: Any])?["personalities"] as? [String: Any])?.keys {
            result.personalities = personalities.sorted()
        }
        let providers = plugins["providers"] as? [String: Any] ?? [:]
        let memoryOptions = providers["memory_options"] as? [[String: Any]] ?? []
        result.memoryProviders = memoryOptions.compactMap { option in
            option["status"] as? String == "ready" ? option["name"] as? String : nil
        }.sorted()
        let contextOptions = providers["context_options"] as? [[String: Any]] ?? []
        let pluginEngines = contextOptions.compactMap { $0["name"] as? String }.filter { !result.contextEngines.contains($0) }
        result.contextEngines += Array(Set(pluginEngines)).sorted()
        return result
    }

    func loadProfileModelDefaults() async -> ProfileModelDefaults? {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return nil }
        do {
            async let optionsRequest = readKeepingAnswer(KeptRoute.modelOptions, profile: profile, owner: owner)
            async let infoRequest = readKeepingAnswer(KeptRoute.modelInfo, profile: profile, owner: owner)
            async let configRequest = readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner)
            let (options, info, config) = try await (optionsRequest, infoRequest, configRequest)
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            return Self.profileModelDefaults(options: options, info: info, config: config)
        } catch {
            // Same fence as the success path: a failure from the dashboard or
            // profile switched away from is not the on-screen page's error.
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            // A read cancelled by leaving the page didn't fail.
            guard !UserFacingError.isCancellation(error) else { return nil }
            errorMessage = AppLocalization.string("Could not load model defaults: \(UserFacingError.message(for: error))")
            return nil
        }
    }

    /// The Model page's catalog and defaults as last read, from the answers
    /// kept on the phone, or nil when they aren't all kept.
    func keptProfileModelDefaults() -> ProfileModelDefaults? {
        guard let options = keptAnswer(KeptRoute.modelOptions),
              let info = keptAnswer(KeptRoute.modelInfo),
              let config = keptAnswer(KeptRoute.config) else { return nil }
        return Self.profileModelDefaults(options: options, info: info, config: config)
    }

    static func profileModelDefaults(
        options: [String: Any],
        info: [String: Any],
        config: [String: Any]
    ) -> ProfileModelDefaults {
        let optionsObject = AnyCodable.from(options).objectValue ?? [:]
        let providers = modelProviders(in: options)
        // Profile config is the persisted default. Hermes stores it under
        // `model.default` and `model.provider`, but `/api/config` flattens
        // `model` to the bare model string and drops the provider, so the
        // provider comes from `/api/model/info` (read from the same config)
        // or the options payload's current selection.
        let modelConfig = config["model"] as? [String: Any] ?? [:]
        let model = [modelConfig["default"] as? String, config["model"] as? String, info["model"] as? String, optionsObject["model"]?.stringValue]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? ""
        let provider = [modelConfig["provider"] as? String, info["provider"] as? String, optionsObject["provider"]?.stringValue]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? ""
        let reasoning = profileReasoningEffort(in: config)
        return ProfileModelDefaults(providers: providers, model: model, provider: provider, reasoning: reasoning)
    }

    func setProfileMainModel(provider: String, model: String, reasoning: String) async -> Bool {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return false }
        let dashboardTicketBridge = owner.bridge
        do {
            // Hermes writes the profile config for it: in turn with every
            // other config save.
            let result = try await ProfileConfigWriteQueue.runThrowing { [self] in
                try await dashboardTicketBridge.requestJSON(
                    path: dashboardPath("/api/model/set", profile: profile),
                    method: "POST",
                    body: ["model": model, "provider": provider, "scope": "main", "profile": profile]
                )
            }
            // Another dashboard took over: stop. A profile switch on this
            // dashboard doesn't stop the save: the model change already
            // reached Hermes, and the captured profile's config must follow
            // it; only what's shown on screen depends on the profile.
            guard ownsDashboardRuntime(owner) else { return false }
            if result["confirm_required"] as? Bool == true {
                if profile == activeProfile {
                    errorMessage = result["confirm_message"] as? String ?? AppLocalization.string("Hermes requires confirmation before using this model.")
                }
                return false
            }
            try await updateProfileConfig(profile: profile) { config in
                var modelConfig = config["model"] as? [String: Any] ?? [:]
                modelConfig["default"] = model
                modelConfig["provider"] = provider
                config["model"] = modelConfig
                Self.setProfileReasoningEffort(reasoning, in: &config)
            }
            // The kept config has the new model now; the catalog, which
            // marks the provider in use (a delegate inherits its models),
            // and the model's info follow it, so the Model page opens on
            // the save next time (#1533).
            Task { [weak self] in
                _ = try? await self?.readKeepingAnswer(KeptRoute.modelOptions, profile: profile, owner: owner)
                _ = try? await self?.readKeepingAnswer(KeptRoute.modelInfo, profile: profile, owner: owner)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return false }
            errorMessage = AppLocalization.string("Could not save model defaults: \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// A bot's default folder, its profile's `terminal.cwd` (Edit Bot's
    /// Default working directory): "" when it has none of its own, nil when
    /// Hermes didn't answer.
    func botDefaultFolder(_ profile: String) async -> String? {
        guard let owner = currentDashboardRuntimeOwner() else { return nil }
        guard let config = try? await owner.bridge.requestJSON(path: dashboardPath(KeptRoute.config, profile: profile)),
              ownsDashboardRuntime(owner) else { return nil }
        let terminal = config["terminal"] as? [String: Any]
        return (terminal?["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Saves a bot's default folder (`terminal.cwd`), where its new chats
    /// and its workstreams given no folder work. Nil once Hermes kept it,
    /// else why not.
    func setBotDefaultFolder(_ profile: String, to folder: String) async -> String? {
        do {
            try await updateProfileConfig(profile: profile) { config in
                var terminal = config["terminal"] as? [String: Any] ?? [:]
                terminal["cwd"] = folder
                config["terminal"] = terminal
            }
            return nil
        } catch is CancellationError {
            return AppLocalization.string("Connect to Hermes to manage bots.")
        } catch {
            return UserFacingError.message(for: error)
        }
    }

    /// A bot's reasoning, its profile's `agent.reasoning_effort` as Hermes
    /// reads it (Medium when unset), for Edit Bot's Model page; nil when
    /// Hermes didn't answer.
    func botReasoningEffort(_ profile: String) async -> String? {
        guard let owner = currentDashboardRuntimeOwner() else { return nil }
        guard let config = try? await owner.bridge.requestJSON(path: dashboardPath(KeptRoute.config, profile: profile)),
              ownsDashboardRuntime(owner) else { return nil }
        return Self.profileReasoningEffort(in: config)
    }

    /// Saves a bot's reasoning (`agent.reasoning_effort` in its profile),
    /// what its new chats and workstreams on its model start with. Whether
    /// Hermes kept it.
    func setBotReasoningEffort(_ profile: String, to effort: String) async -> Bool {
        do {
            try await updateProfileConfig(profile: profile) { config in
                Self.setProfileReasoningEffort(effort, in: &config)
            }
            return true
        } catch {
            return false
        }
    }

    /// Hermes reads a profile's default reasoning from
    /// `agent.reasoning_effort` (its dashboard and Desktop write it there
    /// too). The PUT deep-merges, so an old top-level `reasoning` stays on
    /// disk; loading reads the agent key first, so it no longer wins.
    nonisolated static func setProfileReasoningEffort(_ effort: String, in config: inout [String: Any]) {
        var agentConfig = config["agent"] as? [String: Any] ?? [:]
        agentConfig["reasoning_effort"] = effort
        config["agent"] = agentConfig
        config["reasoning"] = nil
    }

    /// One GET, change and PUT of the whole profile config, run after any
    /// earlier one finishes (ProfileConfigWriteQueue, shared with the
    /// voice settings' own service). Settings pages save independently
    /// (the Model page has three savers), and two overlapping round trips
    /// would let the later PUT put back what the earlier one changed.
    private func updateProfileConfig(
        profile: String,
        _ change: @escaping @MainActor (inout [String: Any]) -> Void
    ) async throws {
        // Sent only to the dashboard it was made on: one queued behind a
        // write that outlives a switch must not reach the next dashboard's
        // profile of the same name.
        let owner = currentDashboardRuntimeOwner()
        try await ProfileConfigWriteQueue.runThrowing { @MainActor [weak self] in
            guard let self, let owner, self.ownsDashboardRuntime(owner) else { throw CancellationError() }
            let bridge = owner.bridge
            let removals = self.offlineChatCache.removals
            var config: [String: Any]
            do {
                config = try await bridge.requestJSON(path: self.dashboardPath(KeptRoute.config, profile: profile))
            } catch DashboardTicketBridgeError.answeredAfterSwitch {
                // Only the read was answered: nothing was written there.
                throw CancellationError()
            }
            guard self.ownsDashboardRuntime(owner) else { throw CancellationError() }
            change(&config)
            do {
                _ = try await bridge.requestJSON(
                    path: self.dashboardPath(KeptRoute.config, profile: profile),
                    method: "PUT",
                    body: ["config": config, "profile": profile]
                )
            } catch DashboardTicketBridgeError.answeredAfterSwitch {
                // Its own dashboard took it, after a switch away: what's kept
                // for that dashboard follows, and the caller still hears it.
                self.keepWrittenAnswer(config, for: KeptRoute.config, profile: profile, owner: owner, removals: removals)
                throw DashboardTicketBridgeError.answeredAfterSwitch
            }
            // What the settings pages open on next is what was just saved.
            self.keepWrittenAnswer(config, for: KeptRoute.config, profile: profile, owner: owner, removals: removals)
        }
    }

    /// The profile's default reasoning effort. Hermes keeps it at
    /// `agent.reasoning_effort`; Conduit used to save a top-level
    /// `reasoning`, which is read only when the real key is unset. A
    /// hand-written `false`/`off` means no reasoning, as on Desktop.
    nonisolated static func profileReasoningEffort(in config: [String: Any]) -> String {
        let agentValue = (config["agent"] as? [String: Any])?["reasoning_effort"]
        for value in [agentValue, config["reasoning"], config["reasoning_effort"]] {
            if let flag = value as? NSNumber, AnyCodable.isBoolean(flag), !flag.boolValue { return "none" }
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !text.isEmpty else { continue }
            return text == "false" || text == "off" || text == "disabled" ? "none" : text
        }
        return "medium"
    }

    /// `GET /api/config/schema` for the active profile. Empty when the
    /// dashboard can't serve it, which settings pages read as "show every
    /// setting".
    func loadProfileConfigSchema() async -> ProfileConfigSchema {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return keptProfileConfigSchema() ?? ProfileConfigSchema() }
        do {
            let json = try await readKeepingAnswer(KeptRoute.configSchema, profile: profile, owner: owner)
            guard profile == activeProfile else { return ProfileConfigSchema() }
            return ProfileConfigSchema(json: json)
        } catch {
            return keptProfileConfigSchema() ?? ProfileConfigSchema()
        }
    }

    /// The schema last read, kept on the phone, or nil when none is.
    func keptProfileConfigSchema() -> ProfileConfigSchema? {
        keptAnswer(KeptRoute.configSchema).map(ProfileConfigSchema.init(json:))
    }

    /// The profile's `fallback_providers`, or nil when the config couldn't load.
    func loadProfileFallbackModels() async -> [ProfileFallbackModel]? {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return nil }
        do {
            let config = try await readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner)
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            return ProfileFallbackModel.list(from: config["fallback_providers"])
        } catch {
            // A failure from the dashboard or profile switched away from is
            // not the on-screen page's error.
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            // A read cancelled by leaving the page didn't fail.
            guard !UserFacingError.isCancellation(error) else { return nil }
            errorMessage = AppLocalization.string("Could not load profile settings: \(UserFacingError.message(for: error))")
            return nil
        }
    }

    /// The fallbacks last read, from the config kept on the phone, or nil
    /// when none is kept.
    func keptProfileFallbackModels() -> [ProfileFallbackModel]? {
        keptAnswer(KeptRoute.config).map { ProfileFallbackModel.list(from: $0["fallback_providers"]) }
    }

    /// Saves the complete entries in order. `PUT /api/config` deep-merges
    /// objects but replaces lists, so the whole list goes up each time.
    func setProfileFallbackModels(_ entries: [ProfileFallbackModel]) async -> Bool {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return false }
        let list = entries.filter(\.isComplete).map(\.jsonObject)
        do {
            try await updateProfileConfig(profile: profile) { config in
                config["fallback_providers"] = list
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            // As for the sibling savers: a save that fails after a dashboard
            // or profile switch has nothing to report to the page on screen.
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return false }
            errorMessage = AppLocalization.string("Could not save fallback models: \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// The subagents' own fallbacks (`delegation.fallback_providers`), or
    /// nil when the config couldn't load. Unset (null) means a subagent on
    /// the chat's model takes the chat's fallbacks.
    func loadDelegateFallbackModels() async -> ProfileFallbackChain? {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return nil }
        do {
            let config = try await readKeepingAnswer(KeptRoute.config, profile: profile, owner: owner)
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            return ProfileFallbackChain(delegationIn: config)
        } catch {
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return nil }
            // A read cancelled by leaving the page didn't fail.
            guard !UserFacingError.isCancellation(error) else { return nil }
            errorMessage = AppLocalization.string("Could not load profile settings: \(UserFacingError.message(for: error))")
            return nil
        }
    }

    func keptDelegateFallbackModels() -> ProfileFallbackChain? {
        keptAnswer(KeptRoute.config).map(ProfileFallbackChain.init(delegationIn:))
    }

    /// Saves the subagents' fallbacks: null for the chat's, else the
    /// complete entries in order (none listed turns fallback off).
    func setDelegateFallbackModels(_ chain: ProfileFallbackChain) async -> Bool {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return false }
        let value: Any = chain.inherits ? NSNull() : chain.entries.filter(\.isComplete).map(\.jsonObject)
        do {
            try await updateProfileConfig(profile: profile) { config in
                var delegation = config["delegation"] as? [String: Any] ?? [:]
                delegation["fallback_providers"] = value
                config["delegation"] = delegation
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return false }
            errorMessage = AppLocalization.string("Could not save fallback models: \(UserFacingError.message(for: error))")
            return false
        }
    }

    func setProfileSetting(_ key: String, value: ProfileSettingValue) async -> Bool {
        let profile = activeProfile
        guard let owner = currentDashboardRuntimeOwner() else { return false }
        let dashboardTicketBridge = owner.bridge
        do {
            if profile == "default" && (key == "context.engine" || key == "memory.provider") {
                let raw = value.textValue ?? ""
                let body = key == "context.engine" ? ["context_engine": raw] : ["memory_provider": raw]
                let removals = offlineChatCache.removals
                // Hermes writes the profile config for it: in turn with
                // every other config save.
                do {
                    try await ProfileConfigWriteQueue.runThrowing {
                        _ = try await dashboardTicketBridge.requestJSON(path: "/api/dashboard/plugin-providers", method: "PUT", body: body)
                    }
                } catch DashboardTicketBridgeError.answeredAfterSwitch {
                    // Its own dashboard took it after a switch away: what's
                    // kept for that dashboard follows below all the same.
                }
                // The page opens on it next time, as on a config it saved,
                // a switch to another profile or dashboard meanwhile included.
                if var config = keptAnswer(KeptRoute.config, profile: profile, on: owner) {
                    setProfileSettingValue(value, in: &config, key: key)
                    keepWrittenAnswer(config, for: KeptRoute.config, profile: profile, owner: owner, removals: removals)
                } else {
                    noteKeptAnswerWrite(for: KeptRoute.config, profile: profile, owner: owner)
                }
                return ownsDashboardRuntime(owner) && profile == activeProfile
            }
            let reasoning = key == ReasoningDisplayMode.settingKey ? value.textValue.flatMap(ReasoningDisplayMode.init(rawValue:)) : nil
            if key == ReasoningDisplayMode.settingKey, reasoning == nil { return false }
            let toolCardsOpen = key == ToolCardsOpenMode.settingKey ? value.textValue.flatMap(ToolCardsOpenMode.init(rawValue:)) : nil
            if key == ToolCardsOpenMode.settingKey, toolCardsOpen == nil { return false }
            if key == ThinkingOpenMode.configKey, value.textValue.flatMap(ThinkingOpenMode.init(rawValue:)) == nil { return false }
            try await updateProfileConfig(profile: profile) { [weak self] config in
                if let reasoning {
                    var display = config["display"] as? [String: Any] ?? [:]
                    reasoning.write(into: &display)
                    config["display"] = display
                } else if let toolCardsOpen {
                    var display = config["display"] as? [String: Any] ?? [:]
                    toolCardsOpen.write(into: &display)
                    config["display"] = display
                } else {
                    self?.setProfileSettingValue(value, in: &config, key: key)
                }
            }
            let savesDisplay = reasoning != nil || toolCardsOpen != nil || key.hasPrefix("display.")
            if savesDisplay { displayPreferencesWriteRevision &+= 1 }
            // The write landed on its own profile; what's mirrored on screen
            // must still be that dashboard's and profile's.
            guard ownsDashboardRuntime(owner), profile == activeProfile else {
                keepSavedDisplayChoice(key, value: value, savesDisplay: savesDisplay, owner: owner, profile: profile)
                return true
            }
            // Only the zone on screen voids a settings read's zone: one saved
            // for a profile switched away from leaves the new one's read alone.
            if key == ProfileTimeZone.configKey { timeZoneWriteRevision &+= 1 }
            if key == ProfileTimeZone.configKey, let zone = value.textValue {
                profileTimeZoneSetting = (profile, zone)
            }
            // The chat on screen follows at once: thinking shown or hidden,
            // review rows, tool progress, thoughts and runs opening.
            if savesDisplay { displayPreferences.applySaved(key, value: value) }
            if key == "approvals.mode", let mode = value.textValue?.lowercased() {
                adoptApprovalMode(mode)
            }
            return true
        } catch DashboardTicketBridgeError.answeredAfterSwitch {
            // The dashboard switched away from took the write: its own
            // profile keeps the choice, as when only the profile changed.
            let savesDisplay = key == ReasoningDisplayMode.settingKey || key == ToolCardsOpenMode.settingKey || key.hasPrefix("display.")
            keepSavedDisplayChoice(key, value: value, savesDisplay: savesDisplay, owner: owner, profile: profile)
            return true
        } catch is CancellationError {
            // A save queued on a dashboard since switched away from: nothing
            // was sent, and the dashboard on screen has nothing to report.
            return false
        } catch {
            guard ownsDashboardRuntime(owner), profile == activeProfile else { return false }
            errorMessage = AppLocalization.string("Could not save \(key): \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// A profile or dashboard switched away from during a display save
    /// keeps the choice it saved on the device, so a return there whose
    /// config read fails still draws it.
    private func keepSavedDisplayChoice(
        _ key: String,
        value: ProfileSettingValue,
        savesDisplay: Bool,
        owner: DashboardRuntimeOwner,
        profile: String
    ) {
        guard savesDisplay else { return }
        var kept = storedDisplayPreferences(dashboardID: owner.dashboardID, profile: profile) ?? ProfileDisplayPreferences()
        kept.applySaved(key, value: value)
        rememberDisplayPreferences(kept, dashboardID: owner.dashboardID, profile: profile)
    }

    func profileSettingValue(in config: [String: Any], key: String) -> ProfileSettingValue? {
        let components = key.split(separator: ".").map(String.init)
        var current: Any = config
        for component in components {
            guard let object = current as? [String: Any], let next = object[component] else { return nil }
            current = next
        }
        // JSON numbers and booleans are both NSNumber, and `as? Bool` also
        // accepts a plain 0 or 1, so a count of 1 would read as a switch.
        if let value = current as? NSNumber {
            return AnyCodable.isBoolean(value) ? .bool(value.boolValue) : .number(value.doubleValue)
        }
        if let value = current as? String { return .text(value) }
        // A stray number in a list is shown as text, so saving the list
        // doesn't drop it.
        if let value = current as? [Any] { return .list(value.map { $0 as? String ?? "\($0)" }) }
        return nil
    }

    private func setProfileSettingValue(_ value: ProfileSettingValue, in config: inout [String: Any], key: String) {
        let components = key.split(separator: ".").map(String.init)
        guard let leaf = components.last else { return }
        let rawValue: Any
        switch value {
        case .bool(let value): rawValue = value
        case .text(let value): rawValue = value
        case .number(let value): rawValue = value
        case .list(let value): rawValue = value
        }
        setNestedValue(rawValue, in: &config, path: Array(components.dropLast()), leaf: leaf)
    }

    private func setNestedValue(_ value: Any, in object: inout [String: Any], path: [String], leaf: String) {
        guard let next = path.first else {
            object[leaf] = value
            return
        }
        var child = object[next] as? [String: Any] ?? [:]
        setNestedValue(value, in: &child, path: Array(path.dropFirst()), leaf: leaf)
        object[next] = child
    }

    func setDisplayPreference(_ key: DisplayPreferenceKey, enabled: Bool) async -> Bool {
        let profile = activeProfile
        let previous = displayPreferences
        applyDisplayPreference(key, enabled: enabled)
        guard let owner = currentDashboardRuntimeOwner() else {
            displayPreferences = previous
            return false
        }
        // A read still out (a switch's, in the background) predates this.
        displayPreferencesWriteRevision &+= 1

        do {
            try await updateProfileConfig(profile: profile) { config in
                var display = config["display"] as? [String: Any] ?? [:]
                switch key {
                case .toolProgress: display["tool_progress"] = enabled ? "on" : "off"
                case .expandTools: display["expand_tools"] = enabled
                }
                config["display"] = display
            }
            displayPreferencesWriteRevision &+= 1
            return true
        } catch DashboardTicketBridgeError.answeredAfterSwitch {
            // Its dashboard took the write after a switch away: the choice
            // remembered for that dashboard and profile stands (issue 4335).
            return false
        } catch {
            // After a dashboard switch the preferences on screen are the next
            // dashboard's (even for a profile of the same name): nothing to
            // restore over them and nothing to report. Hermes never took the
            // choice (a config read answered late sends nothing), so the one
            // remembered for the dashboard and profile left goes back
            // (issue 4372).
            guard ownsDashboardRuntime(owner), profile == activeProfile else {
                forgetUnsentDisplayChoice(key, enabled: enabled, previous: previous, owner: owner, profile: profile)
                return false
            }
            displayPreferences = previous
            errorMessage = AppLocalization.string("Could not save display preference: \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// A display choice remembered for a dashboard or profile switched away
    /// from before Hermes took it goes back to what it was, unless a read
    /// there has remembered another since.
    private func forgetUnsentDisplayChoice(
        _ key: DisplayPreferenceKey,
        enabled: Bool,
        previous: ProfileDisplayPreferences,
        owner: DashboardRuntimeOwner,
        profile: String
    ) {
        guard var kept = storedDisplayPreferences(dashboardID: owner.dashboardID, profile: profile) else { return }
        switch key {
        case .toolProgress:
            guard kept.showToolProgress == enabled else { return }
            kept.showToolProgress = previous.showToolProgress
        case .expandTools:
            guard kept.expandToolsByDefault == enabled else { return }
            kept.expandToolsByDefault = previous.expandToolsByDefault
        }
        rememberDisplayPreferences(kept, dashboardID: owner.dashboardID, profile: profile)
    }

    private func applyDisplayPreference(_ key: DisplayPreferenceKey, enabled: Bool) {
        switch key {
        case .toolProgress: displayPreferences.showToolProgress = enabled
        case .expandTools: displayPreferences.expandToolsByDefault = enabled
        }
    }

    func dashboardPath(_ path: String, profile: String) -> String {
        DashboardPath.withProfile(path, profile: profile)
    }

    /// Hermes' value wins and is kept on the phone; a read that fails keeps
    /// the last value this profile had, else Hermes' own default
    /// (interrupt), so Settings never shows a mode Hermes doesn't use.
    func loadBusyInputMode(using client: HermesClient) async {
        // The profile that answers is the client's own: every read it sends
        // carries that profile (or none, for the server's default). Profile
        // discovery can adopt a fallback before this task starts, and then
        // `activeProfile` already names the fallback while this client still
        // addresses the profile that went: reading `activeProfile` here would
        // ask the old profile and cache its answer under the new one's key.
        let addressed = client.profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profile = addressed.isEmpty ? "default" : addressed
        guard profile == activeProfile else { return }
        let key = busyInputModeCacheKey
        // Shown while Hermes answers, and kept if it can't.
        restoreBusyInputMode()
        let revision = busyInputModeWriteRevision
        do {
            let mode: BusyInputMode
            do {
                mode = try await client.busyInputMode()
            } catch is HermesClient.BusyInputModeKeptOnPhone {
                // The Webapp: the profile's own setting, which Conduit for
                // desktop reads and writes too.
                guard let owner = currentDashboardRuntimeOwner() else { return }
                let config = try await owner.bridge.requestJSON(path: dashboardPath(KeptRoute.config, profile: profile))
                mode = Self.profileBusyInputMode(in: config)
            }
            // A switch away while this was out reads its own, a mode picked
            // meanwhile is newer, and discovery can re-home the connection
            // before the replacement client is installed.
            guard self.client === client, revision == busyInputModeWriteRevision,
                  profile == activeProfile else { return }
            if busyInputMode != mode { busyInputMode = mode }
            defaults.set(mode.rawValue, forKey: key)
        } catch {}
    }

    /// The profile's `display.busy_input_mode`; unset is Hermes' default,
    /// Interrupt.
    nonisolated static func profileBusyInputMode(in config: [String: Any]) -> BusyInputMode {
        BusyInputMode.fromGatewayValue((config["display"] as? [String: Any])?["busy_input_mode"] as? String)
    }

    /// Another profile: the busy mode it last had here, until Hermes
    /// answers for it.
    func restoreBusyInputMode() {
        let mode = defaults.string(forKey: busyInputModeCacheKey).flatMap(BusyInputMode.init(rawValue:)) ?? .interrupt
        if busyInputMode != mode { busyInputMode = mode }
    }

    /// The busy mode last read from or saved to Hermes, per server and profile.
    private var busyInputModeCacheKey: String {
        let server = defaults.string(forKey: Self.chatResumeServerIdentityKey) ?? ""
        return "\(Self.busyInputModeCachePrefix)\(server)|\(activeProfile)"
    }

    static let busyInputModeCachePrefix = "conduit.busyInputMode.v1."

    func setBusyInputMode(_ mode: BusyInputMode) async -> Bool {
        guard let client else { return false }
        let previous = busyInputMode
        // The profile that takes the write, captured before it.
        let key = busyInputModeCacheKey
        let profile = activeProfile
        let owner = currentDashboardRuntimeOwner()
        busyInputMode = mode
        busyInputModeWriteRevision &+= 1
        do {
            if let setBusyInputMode = chatResumeLifecycleOperations.setBusyInputMode {
                try await setBusyInputMode(client, mode)
            } else if client.speaksSessionAuthority {
                // The Webapp keeps none of its own for Conduit: the
                // profile's setting, which the desktop shares.
                try await updateProfileConfig(profile: activeProfile) { config in
                    var display = config["display"] as? [String: Any] ?? [:]
                    display["busy_input_mode"] = mode.rawValue
                    config["display"] = display
                }
            } else {
                try await client.setBusyInputMode(mode)
            }
            defaults.set(mode.rawValue, forKey: key)
            return true
        } catch {
            // As for the sibling savers: a save that fails after a dashboard
            // or profile switch leaves the mode that one restored, and has
            // nothing to report to the page on screen. Split in two on
            // purpose (issue 3538): a nil owner (no runtime was on screen
            // when the save started) falls through to put the mode back and
            // report, which the siblings' single guard would skip.
            if let owner, !ownsDashboardRuntime(owner) { return false }
            guard profile == activeProfile else { return false }
            busyInputMode = previous
            errorMessage = AppLocalization.string("Could not save message behavior: \(UserFacingError.message(for: error))")
            return false
        }
    }
}

extension ProfileDisplayPreferences {
    /// What a successful save of Settings' `key` changes here: the chat on
    /// screen's copy, or the stored one of a profile left during the save.
    mutating func applySaved(_ key: String, value: ProfileSettingValue) {
        switch key {
        case ReasoningDisplayMode.settingKey:
            guard let reasoning = value.textValue.flatMap(ReasoningDisplayMode.init(rawValue:)) else { return }
            showReasoning = reasoning == .show
            thinkingOnRequest = reasoning != .off
        case "display.memory_notifications":
            showReviews = Self.showsReviews(value.textValue)
        case "display.tool_progress":
            showToolProgress = value.textValue != "off"
        case ThinkingOpenMode.configKey:
            openThinking = ThinkingOpenMode(configValue: value.textValue)
        case "display.expand_tools":
            if let expand = value.boolValue { expandToolsByDefault = expand }
        case ToolCardsOpenMode.settingKey:
            guard let toolCardsOpen = value.textValue.flatMap(ToolCardsOpenMode.init(rawValue:)) else { return }
            expandToolsByDefault = toolCardsOpen == .always
            if toolCardsOpen != .always { openRunningSteps = toolCardsOpen == .running }
        default:
            break
        }
    }
}
