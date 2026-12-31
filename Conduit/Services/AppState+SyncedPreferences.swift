//
//  AppState+SyncedPreferences.swift
//  Conduit
//
//  Which preferences this device shares with its others through the
//  plugin (SyncedPreferences.swift, #1089), and when it syncs them: on
//  every connect and profile switch, a moment after a shared preference
//  changes here, and when Settings > Sync across devices opens.
//

import Foundation

extension AppState {
    /// One ledger per dashboard and profile: the host keeps one set per
    /// profile.
    var syncedPreferencesScope: String? {
        guard connection != nil, let dashboardID = activeDashboardID else { return nil }
        return "\(dashboardID.uuidString)|\(activeProfile)"
    }

    var supportsSyncedPreferences: Bool {
        notifierPlugin.reports(SyncedPreferencesEngine.capability)
    }

    /// Whether a synced preference reaches the other devices from here: sync
    /// is on and this Hermes' plugin keeps them.
    var sharesSyncedPreferences: Bool {
        syncedPreferences.isEnabled && supportsSyncedPreferences
    }

    func setSyncedPreferencesEnabled(_ enabled: Bool, start: SyncedPreferencesStart = .useHost) async {
        // Settings' scope labels read it through here, not the controller.
        objectWillChange.send()
        syncedPreferences.setEnabled(enabled)
        guard enabled else { return }
        await syncPreferences(start: start)
    }

    /// Replaces this host's copy with this device's preferences: the way
    /// to bring them to a new host.
    func copyPreferencesToHost() async {
        await syncPreferences(start: .useDevice)
    }

    /// Whether the host already keeps preferences from another device, so
    /// turning sync on should ask which side wins. Nil when it can't tell.
    func hostHasSyncedPreferences() async -> Bool? {
        guard supportsSyncedPreferences, let bridge = dashboardTicketBridge else { return nil }
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: activeProfile)
        guard let response = try? await bridge.requestJSON(path: path) else { return nil }
        return SyncedPreferencesEngine.hostValues(response).map { !$0.isEmpty }
    }

    /// Whether the dashboard on screen's categories (`current`, canonical)
    /// go over the profile's host copy in its sync, marked or not: changed
    /// since its ledger, or, with no ledger yet, on a dashboard this phone
    /// already agreed on a copy with. That one merges the two rather than
    /// taking the host's in this one's place: the host keeps a copy per
    /// profile, and this phone's holds the other's synced filings (issue
    /// 4367). Until a sync of the profile lands, each one merges again (it
    /// changes nothing the second time), so a first pairing whose PUT failed
    /// isn't lost once another profile's sync clears the dashboard's unsent
    /// mark. A dashboard's very first sync takes the host's.
    func screenChatCategoriesGoOverHost(
        ledger: SyncedPreferencesLedgerEntry?,
        start: SyncedPreferencesStart,
        current: String?
    ) -> Bool {
        if let ledger { return current != ledger.lastLocal[ChatCategories.syncKey] }
        return start == .useHost && hasAnyChatCategoriesBase(dashboardIDOnScreen)
    }

    /// Shares this device's changes and takes the host's. Quiet when sync
    /// is off or the host's plugin predates it. `onlyIfChanged` skips the
    /// request when nothing shared changed here (most preference writes are
    /// other keys).
    func syncPreferences(start: SyncedPreferencesStart = .useHost, onlyIfChanged: Bool = false) async {
        let controller = syncedPreferences
        controller.observeLocalChanges { [weak self] in await self?.syncPreferences(onlyIfChanged: true) }
        guard controller.isEnabled, supportsSyncedPreferences,
              let scope = syncedPreferencesScope, let bridge = dashboardTicketBridge else { return }
        guard controller.begin(start) else { return }
        defer {
            if let owed = controller.end() {
                Task { await self.syncPreferences(start: owed) }
            } else if controller.status == .syncing {
                // A sync dropped for another host or profile leaves no status behind.
                controller.status = .idle
            }
        }
        controller.keepLedgers(dashboardIDs: Set(savedDashboardRegistry.dashboards.map(\.id.uuidString)))

        let profile = activeProfile
        let owedDashboard = activeDashboardID
        let owed = owedSyncedKeys(owedDashboard)
        let path = DashboardPath.withProfile(SyncedPreferencesEngine.path, profile: profile)
        // Another host or profile by the time an answer comes: its values
        // aren't this one's.
        // Sync turned off meanwhile: nothing it brings back is applied.
        let isCurrent = { [weak self] in
            bridge === self?.dashboardTicketBridge && self?.syncedPreferencesScope == scope && controller.isEnabled
        }
        let ledger = start == .useDevice ? nil : controller.ledger(for: scope)
        let slots = syncedPreferenceSlots
        do {
            var host: [String: Any]?
            if ledger == nil, start == .useHost {
                let response = try await bridge.requestJSON(path: path)
                guard isCurrent() else { return }
                guard let values = SyncedPreferencesEngine.hostValues(response) else {
                    controller.status = .failed(AppLocalization.string("The host's answer wasn't readable.", table: .settings))
                    return
                }
                host = values
            }
            // Categories changed here go over the host's copy (issue 3899):
            // marked while it was another dashboard's, or since its ledger,
            // which a far send that landed meanwhile doesn't move.
            let categoriesChanged = screenChatCategoriesGoOverHost(
                ledger: ledger, start: start,
                current: slots.first { $0.key == ChatCategories.syncKey }.flatMap { SyncedPreferencesEngine.canonical($0.read()) }
            )
            let sendsUnsentCategories = try await layUnsentChatCategoriesOverHost(host, start: start, changedHere: categoriesChanged, profile: profile) {
                let response = try await bridge.requestJSON(path: path)
                guard isCurrent() else { return nil }
                guard let values = SyncedPreferencesEngine.hostValues(response) else {
                    throw URLError(.cannotParseResponse)
                }
                return values
            }
            guard isCurrent() else { return }
            let before = SyncedPreferencesEngine.snapshot(slots)
            var changes = SyncedPreferencesEngine.changes(slots: slots, ledger: ledger, host: host, start: start)
            if sendsUnsentCategories { changes[ChatCategories.syncKey] = chatCategories.value ?? NSNull() }
            // Changed here while this dashboard was off screen: sent over the
            // host's copy on a first sync too (a later one already sends
            // what differs from its ledger).
            if ledger == nil, start == .useHost {
                for slot in slots where owed.contains(slot.key) && changes[slot.key] == nil {
                    changes[slot.key] = slot.read() ?? NSNull()
                }
            }
            // A value held back during a call isn't owed here: syncWhenReleased
            // brings it once the call ends.
            if onlyIfChanged, ledger != nil, changes.isEmpty {
                if isCurrent() { await syncSharedChats() }
                return
            }
            controller.status = .syncing
            // Sent even with nothing to upload: the answer is the host's
            // current set, which is what gets applied.
            let response = try await bridge.requestJSON(path: path, method: "PUT", body: [
                "installation_id": agentSettings.installationID,
                "device": SyncedPreferencesController.deviceName,
                "changes": changes,
            ])
            guard isCurrent() else { return }
            guard let values = SyncedPreferencesEngine.hostValues(response) else {
                controller.status = .failed(AppLocalization.string("The host's answer wasn't readable.", table: .settings))
                return
            }
            let entry = SyncedPreferencesEngine.apply(
                host: values,
                slots: slots, uploaded: Set(changes.keys), ledger: ledger, before: before
            )
            controller.setLedger(entry, for: scope)
            clearSyncedKeysOwed(owed, dashboardID: owedDashboard)
            noteScreenChatCategoriesSynced(host: values, sentUnsent: sendsUnsentCategories, profile: profile)
            if !(entry.held?.isEmpty ?? true) {
                controller.syncWhenReleased(isHeld: { [weak self] in self?.holdsSyncedVoicePreferences ?? false }) { [weak self] in
                    await self?.syncPreferences()
                }
            }
            controller.status = .synced(entry.syncedAt ?? Date())
            // Drafts and stars share the plugin connection after preferences.
            if isCurrent() { await syncSharedChats() }
        } catch {
            guard isCurrent() else { return }
            controller.status = .failed(UserFacingError.message(for: error))
        }
    }

    /// Every preference shared with the host, read and written for the
    /// active profile. Built for each sync and never stored.
    var syncedPreferenceSlots: [SyncedPreferenceSlot] {
        let defaults = syncedPreferences.defaults
        var slots: [SyncedPreferenceSlot] = [
            .defaults("app.accent", ConduitAccent.storageKey, .string, in: defaults),
            .defaults("app.chat_text_size", ChatTypography.preferenceKey, .int, in: defaults),
            .defaults("app.chat_font_style", ChatTypography.fontStylePreferenceKey, .string, in: defaults),
            .defaults("app.haptics", Haptics.preferenceKey, .bool, in: defaults),
            .defaults("app.tool_step_haptics", Haptics.toolStepsPreferenceKey, .bool, in: defaults),
            .defaults("app.return_key_sends", ComposerReturnKey.preferenceKey, .bool, in: defaults),
            .defaults("app.stop_at_reply_start", ChatReplyStartPreference.key, .bool, in: defaults),
            .defaults("app.main_button_new_chat", V2MainButtonPreference.key, .bool, in: defaults),
            .defaults("app.tabs", V2TabLayout.key, .strings, in: defaults),
            .defaults("app.sessions_bar_profiles", V2SessionsBarPreferences.Profiles.key, .string, in: defaults),
            sessionsBarProjectsSlot,
            .defaults("app.chat_voice_button", ChatVoiceButtonAction.key, .string, in: defaults),
            .defaults("app.project_chats", ProjectChatsInChats.key, .string, in: defaults),
            .defaults("app.group_chats_in_chats", GroupChatsInChats.key, .bool, in: defaults),
            .defaults("app.take_over_chats", ChatTakeoverPreference.automaticKey, .bool, in: defaults),
            .defaults("app.live_activities", LiveTurnActivities.enabledDefaultsKey, .bool, in: defaults),
            .defaults("dictation.engine", DictationEngine.preferenceKey, .string, in: defaults),
            .defaults("voice_message.engine", VoiceMessageEngine.preferenceKey, .string, in: defaults),
            // Custom words and corrections are kept by the plugin itself, one
            // list per Hermes (DictationVocabularyStore, issue 4858).
            .defaults("voice.read_aloud_speed", ReadAloudSpeed.preferenceKey, .double, in: defaults),
            .defaults("voice.read_replies_aloud", ReadRepliesAloud.preferenceKey, .bool, in: defaults),
            .defaults("voice.keep_screen_awake", VoiceScreenAwake.preferenceKey, .bool, in: defaults),
            .defaults("voice.animate_call_orb", LiveVoiceOrbPower.preferenceKey, .bool, in: defaults),
        ]
        let carPlay = CarPlayPreferences.shared
        for (key, localKey, kind) in [
            ("carplay.shortcuts", CarPlayPreferences.shortcutsKey, SyncedPreferenceSlot.Kind.json),
            ("carplay.sounds", CarPlayPreferences.soundsKey, .bool),
            ("carplay.choose_chat_first", CarPlayPreferences.chooseChatFirstKey, .bool),
        ] {
            let stored = SyncedPreferenceSlot.defaults(key, localKey, kind, in: defaults)
            slots.append(SyncedPreferenceSlot(key: key, read: stored.read, write: {
                stored.write($0)
                carPlay.reload()
            }))
        }
        slots.append(hiddenChatProjectsSlot)
        slots.append(hiddenChatSourcesSlot)
        slots.append(studioRoomsSlot)
        slots.append(voicePreferencesSlot)
        slots.append(savedDashboardsSlot)
        slots.append(pinnedChatOrderSlot)
        slots.append(botOrderSlot)
        slots.append(groupRoomOrderSlot)
        slots.append(botCategoryOrderSlot)
        slots.append(groupRoomCategoriesSlot)
        slots.append(chatCategoriesSlot)
        slots.append(projectOrderSlot)
        return slots
    }

    /// The active profile's projects left out of Chats (Filter ▸ Projects):
    /// project ids are the profile's own, as is the host's copy, and this
    /// phone keeps them per dashboard, so another host's never come here.
    private var hiddenChatProjectsSlot: SyncedPreferenceSlot {
        let defaults = syncedPreferences.defaults
        let dashboard = Self.dashboardPreferenceBucket(activeDashboardID)
        let profile = activeProfile
        return SyncedPreferenceSlot(
            key: "app.hidden_chat_projects",
            read: {
                let ids = HiddenChatProjects.ids(
                    in: defaults.object(forKey: HiddenChatProjects.key), dashboard: dashboard, profile: profile
                )
                return ids.isEmpty ? nil : ids.sorted()
            },
            write: { value in
                let stored = HiddenChatProjects.setting(
                    Set(value as? [String] ?? []),
                    dashboard: dashboard,
                    profile: profile,
                    in: defaults.object(forKey: HiddenChatProjects.key)
                )
                defaults.set(stored, forKey: HiddenChatProjects.key)
            }
        )
    }

    /// How each Studio film's Room is kept (Opens first, the order, hidden
    /// agents), for this dashboard's films. Each film carries when it was
    /// last changed, so the newer choice wins whichever copy arrives last.
    private var studioRoomsSlot: SyncedPreferenceSlot {
        let dashboard = Self.dashboardPreferenceBucket(activeDashboardID)
        return SyncedPreferenceSlot(
            key: StudioRoomChoicesStore.syncKey,
            read: { StudioRoomChoicesStore.shared.synced(dashboard: dashboard) },
            write: { StudioRoomChoicesStore.shared.takeSynced($0, dashboard: dashboard) },
            merge: .newestPerItem
        )
    }

    /// The active profile's sources left out of Chats (Filter ▸ Sources ▸
    /// Show in Chats, issue 3483), kept per dashboard like hidden projects,
    /// so another host's choice never comes here.
    private var hiddenChatSourcesSlot: SyncedPreferenceSlot {
        let defaults = syncedPreferences.defaults
        let dashboard = Self.dashboardPreferenceBucket(activeDashboardID)
        let profile = activeProfile
        return SyncedPreferenceSlot(
            key: HiddenChatSources.syncKey,
            read: {
                let sources = HiddenChatSources.sources(
                    in: defaults.object(forKey: HiddenChatSources.key), dashboard: dashboard, profile: profile
                )
                return sources.isEmpty ? nil : sources.map(\.rawValue).sorted()
            },
            write: { value in
                let stored = HiddenChatSources.setting(
                    Set((value as? [String] ?? []).compactMap(SessionSource.init(rawValue:))),
                    dashboard: dashboard,
                    profile: profile,
                    in: defaults.object(forKey: HiddenChatSources.key)
                )
                defaults.set(stored, forKey: HiddenChatSources.key)
            }
        )
    }

    /// Projects hidden takes a stored Projects page with it, whichever device
    /// turned the switch off, so this device's list doesn't come back to a
    /// page the ruling says showing Projects starts away from. The page is
    /// this device's own, so only the write here clears it.
    private var sessionsBarProjectsSlot: SyncedPreferenceSlot {
        let defaults = syncedPreferences.defaults
        let stored = SyncedPreferenceSlot.defaults(
            "app.sessions_bar_projects", V2SessionsBarPreferences.showsProjectsKey, .bool, in: defaults
        )
        return SyncedPreferenceSlot(key: "app.sessions_bar_projects", read: stored.read, write: { value in
            stored.write(value)
            if (value as? Bool) == false {
                let usesV2 = defaults.object(forKey: V2ShellPreference.key) as? Bool
                    ?? V2ShellPreference.defaultValue
                V2SessionsBarControls.clearStoredProjectsPageForSyncedOff(usesV2: usesV2, defaults: defaults)
            }
        })
    }

    /// Fields of the Voice preferences that stay on this device: who pays
    /// for GPT-Live calls (chosen only after a confirmation here) and the
    /// mute of the call in progress.
    static let deviceOnlyVoicePreferenceKeys: Set<String> = [
        "outputMuted", "gptLiveBilling", "gptLiveAPIHermesCalls", "gptLiveAPIMaxMinutes",
        "gptLiveNousHermesCalls",
    ]

    /// The active profile's Voice preferences (mode, voices, live style,
    /// conversation): the host already keeps one set per profile.
    private var voicePreferencesSlot: SyncedPreferenceSlot {
        SyncedPreferenceSlot(
            key: "voice.preferences",
            read: { [weak self] in
                guard let data = self?.storedActiveVoicePreferencesData,
                      var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
                for key in Self.deviceOnlyVoicePreferenceKeys { object.removeValue(forKey: key) }
                return object
            },
            write: { [weak self] value in
                guard let self else { return }
                var merged = value as? [String: Any] ?? [:]
                let local = self.storedActiveVoicePreferencesData
                    .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
                for key in Self.deviceOnlyVoicePreferenceKeys {
                    merged[key] = local[key]
                }
                guard JSONSerialization.isValidJSONObject(merged),
                      let data = try? JSONSerialization.data(withJSONObject: merged),
                      let preferences = try? JSONDecoder().decode(VoiceProfilePreferences.self, from: data) else { return }
                self.adoptSyncedVoicePreferences(preferences)
            },
            canApply: { [weak self] in self?.holdsSyncedVoicePreferences == false }
        )
    }

    /// The other saved dashboards, by address only: one added on another
    /// device shows up here asking for its sign-in. Removing one here never
    /// removes it elsewhere. A saved dashboard's address on the other
    /// scheme is that dashboard, not another (issue 4176): its sign-in or
    /// Repair moves it here.
    private var savedDashboardsSlot: SyncedPreferenceSlot {
        SyncedPreferenceSlot(
            key: "app.dashboards",
            read: { [weak self] in
                guard let self else { return nil }
                return self.savedDashboardRegistry.dashboards.map(\.normalizedURL).sorted()
            },
            write: { [weak self] value in
                guard let self else { return }
                for url in value as? [String] ?? [] {
                    guard let normalized = try? ConnectionURLPolicy.normalizedBaseURL(url), normalized == url,
                          self.savedDashboardRegistry.dashboard(claiming: normalized) == nil,
                          self.savedDashboardRegistry.dashboard(onOtherSchemeOf: normalized) == nil else { continue }
                    self.registerDashboard(forNormalizedURL: normalized)
                }
            },
            merge: .addOnly
        )
    }
}
