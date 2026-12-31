//
//  AppState+NeedsYou.swift
//  Conduit
//
//  Hermes is waiting on you (issue 1705): reads every profile's waits from
//  the plugin (NeedsYouStore), and opens a waiting chat at its card. The
//  list, the banner and the chips only open: an approval is answered on its
//  chat's own card, which shows the whole command. A question whose chat
//  has no card gets the one its row carries (issue 2556).
//

import Foundation

extension AppState {
    /// Whether this dashboard's plugin lists what Hermes waits on.
    var servesNeedsYou: Bool {
        notifierPlugin.reports(NeedsYouStore.capability)
    }

    /// The profiles whose waits are read: every one the strip shows.
    var needsYouProfiles: [String] {
        profiles.isEmpty ? [activeProfile] : profiles
    }

    /// Reads every profile's waits. Quiet on failure: a profile that can't
    /// be read, or a connection that dropped for a moment, keeps what it
    /// last showed; only a dashboard without the list clears it. Reads
    /// asked for while one runs (a burst of pushes) make one more read
    /// after it, never several at once. `force` (all but the poll) reads
    /// the other combined dashboards' waits however fresh they are.
    func refreshNeedsYou(force: Bool = true) async {
        if force { combinedDashboardWaitsForced = true }
        // The other combined dashboards are read beside this one's, never
        // ahead of it: a slow one doesn't hold back a push's wait here.
        let others = Task { @MainActor [weak self] in await self?.refreshOtherCombinedDashboards() }
        await needsYou.coalescing { [weak self] in
            await self?.readNeedsYou()
        }
        await others.value
        publishPendingNeedsYouWidgetPass()
    }

    /// The widget counts what the list shows, so a finished pass of this
    /// dashboard's waits waits for the other combined dashboards' reads
    /// too. A refresh whose asks joined passes already out leaves it to the
    /// refresh that owns them, which ends after them; the generation keeps
    /// a switch or sign-out in the meantime off it. A failed far read
    /// keeps that dashboard's old waits listed, so it renews nothing, as a
    /// failed read here doesn't.
    func publishPendingNeedsYouWidgetPass() {
        guard !needsYou.isReading, !otherCombinedReads.isReading else { return }
        let farReadFailed = needsYouWidgetFarReadFailed
        needsYouWidgetFarReadFailed = false
        guard let pass = needsYouWidgetPendingPass else { return }
        needsYouWidgetPendingPass = nil
        guard !farReadFailed else { return }
        publishNeedsYouWidget(dashboardID: pass.dashboardID, generation: pass.generation)
    }

    /// The other combined dashboards' waits, chats (less often, stage 4b),
    /// bots (every few minutes, stage 4c) and group chats (once a minute),
    /// read through their kept connections, coalesced apart from this
    /// dashboard's reads.
    func refreshOtherCombinedDashboards() async {
        await otherCombinedReads.coalescing { [weak self] in
            // Taken as each pass starts, so a forced ask that waited for
            // the pass before reads in full.
            let force = self?.combinedDashboardWaitsForced ?? false
            self?.combinedDashboardWaitsForced = false
            await self?.readOtherCombinedDashboardsNeedsYou(force: force)
            await self?.readOtherCombinedDashboardsChats()
            await self?.readOtherCombinedDashboardsBots()
            await self?.readOtherCombinedDashboardsRooms()
        }
    }

    /// Whether Needs you has a list to show: this dashboard's plugin keeps
    /// one, or another combined dashboard listed a wait.
    var offersNeedsYouList: Bool {
        servesNeedsYou || !needsYou.otherDashboards.isEmpty
    }

    /// How long another combined dashboard's waits stand before the poll
    /// reads them again, as its chats do: a wait's push reads at once, so
    /// the poll is the recovery (issue 3282).
    static let combinedDashboardWaitsMaxAge: TimeInterval = combinedDashboardChatsMaxAge

    /// How long before another combined dashboard's plugin that didn't
    /// answer the Needs you pass's capabilities ask is asked again.
    static let combinedDashboardNameRetryInterval: TimeInterval = 300

    /// The other combined dashboards' waits, each read through its kept
    /// connection for every one of its profiles (all-live stage 4a). Quiet
    /// on failure, as this dashboard's: a profile that can't be read keeps
    /// what it showed, and a dashboard let go says nothing more. Unless
    /// `force`, a profile read through the same kept connection within
    /// `combinedDashboardWaitsMaxAge` isn't read again.
    func readOtherCombinedDashboardsNeedsYou(force: Bool = true, now: Date = Date()) async {
        // `now` is the pass's start; an attempt's clock runs from when it is
        // made, after the reads before it (#3143).
        let passStarted = Date()
        // Only a pass that ran to its end says the far waits read clean: one
        // left early (off screen) keeps an earlier failure held.
        var failedThisPass = false
        let kept = keptDashboardRuntimes.filter { isInCombinedGroup($0.key) && $0.key != activeDashboardID }
        needsYou.forgetOtherDashboards(otherThan: Set(kept.keys))
        keptDashboardProfiles = keptDashboardProfiles.filter { id, read in
            kept[id].map { ObjectIdentifier($0.bridge) == read.bridge } == true
        }
        let keptBridges = Set(kept.values.map { ObjectIdentifier($0.bridge) })
        combinedDashboardWaitsReadAt = combinedDashboardWaitsReadAt.filter { keptBridges.contains($0.value.bridge) }
        for (id, runtime) in kept.sorted(by: { $0.value.keptAt < $1.value.keptAt }) {
            guard isSceneActive else { return }
            // This pass owns the dashboard only while it stays kept on the
            // same connection, in the combined group, and still isn't the
            // active dashboard. A switch/reset while any await is out
            // supersedes it: its old list must not assign waits or clear
            // notifications against the newly active/reset list.
            var superseded = false
            let ownsDashboard: () -> Bool = { [self] in
                NotificationClear.readIsStillCurrent(
                    isSceneActive: isSceneActive,
                    dashboardMatches: keptDashboardRuntimes[id]?.bridge === runtime.bridge
                        && activeDashboardID != id,
                    runtimeMatches: isInCombinedGroup(id)
                )
            }
            guard let profiles = await keptDashboardProfileNames(id, runtime) else { continue }
            guard ownsDashboard() else { continue }
            // Its plugin's capabilities, asked once per kept connection, so a
            // dashboard on an IP address takes its Hermes' name with no bots
            // shown, and a plugin without the route isn't asked every poll
            // (Dashboard names). One that didn't answer (a timeout, a 5xx, or
            // no route) is asked again after a while, not only when the
            // connection is replaced (issue 2948).
            let bridgeID = ObjectIdentifier(runtime.bridge)
            let asked = combinedDashboardNameReads[id]
            let attemptAt = now.addingTimeInterval(Date().timeIntervalSince(passStarted))
            if asked?.bridge != bridgeID || asked?.retryAt.map({ $0 <= attemptAt }) == true {
                combinedDashboardNameReads[id] = (bridgeID, attemptAt.addingTimeInterval(Self.combinedDashboardNameRetryInterval))
                if await combinedDashboardCapabilities(id, runtime) != nil, combinedDashboardNameReads[id]?.bridge == bridgeID {
                    combinedDashboardNameReads[id] = (bridgeID, nil)
                }
            }
            guard ownsDashboard() else { continue }
            // A room's id is its host's own: another Hermes' room can share
            // the open room's id, so a room wait counts as open only from a
            // dashboard of this one's Hermes (issue 2631), bots or none
            // (issue 2741).
            // Asked per item, after the read: the read itself can bring
            // the shared wait that makes the two one Hermes.
            func sameHermes() -> Bool {
                let hermes = combinedHermesGroups
                // The open room's dashboard: another one's, open in place, or this one.
                let open = activeRoomSurface?.dashboardID ?? activeDashboardID
                return hermes[open] != nil && hermes[open] == hermes[id]
            }
            var readProfilesForReconcile: Set<String> = []
            var everyProfileRead = true
            // Boundary for waiting reconciliation: only notifications already
            // delivered when this dashboard's list reads begin can be judged
            // by them. One arriving during the reads belongs to the next pass.
            let readStarted = Date()
            for profile in profiles {
                guard isSceneActive else { return }
                guard ownsDashboard() else { superseded = true; break }
                let readKey = "\(id.uuidString)|\(profile.lowercased())"
                let readAt = now.addingTimeInterval(Date().timeIntervalSince(passStarted))
                if !force, let last = combinedDashboardWaitsReadAt[readKey], last.bridge == bridgeID,
                   readAt.timeIntervalSince(last.at) < Self.combinedDashboardWaitsMaxAge { continue }
                combinedDashboardWaitsReadAt[readKey] = (bridgeID, readAt)
                let path = DashboardPath.withProfile(NeedsYouStore.path, profile: profile)
                let response = try? await readKeptDashboardJSON(runtime.bridge, path: path)
                let listed = response.flatMap { NeedsYouItem.items(listed: $0, profile: profile, installationID: PushNotificationService.shared.installationID) }
                // Let go, or opened, while the read was out: not this pass's.
                guard ownsDashboard() else {
                    superseded = true
                    if combinedDashboardWaitsReadAt[readKey]?.bridge == bridgeID,
                       combinedDashboardWaitsReadAt[readKey]?.at == readAt {
                        combinedDashboardWaitsReadAt[readKey] = nil
                    }
                    break
                }
                // A read that failed, timed out or brought no list back
                // doesn't hold the gate: the next pass asks again, as the
                // chats and profile reads do.
                // Only a failed read that leaves old waits listed makes the
                // count stale: a dashboard without the route lists none.
                if listed == nil, needsYou.otherDashboards[id]?.contains(where: { profilesMatch($0.profile, profile) }) == true {
                    needsYouWidgetFarReadFailed = true
                    failedThisPass = true
                }
                if listed == nil { everyProfileRead = false }
                if listed == nil, combinedDashboardWaitsReadAt[readKey]?.bridge == bridgeID,
                   combinedDashboardWaitsReadAt[readKey]?.at == readAt {
                    combinedDashboardWaitsReadAt[readKey] = nil
                }
                guard let listed else { continue }
                // A profile a strip tap found deleted while the read was
                // out stays gone (issue 2646).
                guard currentKeptProfiles(id, else: profiles).contains(where: { profilesMatch($0, profile) }) else { continue }
                needsYou.applyOther(
                    listed,
                    profile: profile,
                    dashboardID: id,
                    isOpenChat: {
                        Self.otherDashboardWaitIsOpen($0, sameHermes: sameHermes, isOpenChat: self.isOpenChat,
                                                      openRoomDashboardID: self.activeRoomSurface?.dashboardID)
                    }
                )
                readProfilesForReconcile.insert(profile)
                takeBackQuestionCardsNoLongerListed(profile: profile, dashboardID: id)
            }
            // Superseded or let go: don't consume its kept waits or reconcile
            // notifications from a list that belongs to another dashboard
            // now (or a list already reset).
            guard !superseded, ownsDashboard() else { continue }
            needsYou.forgetOther(id, profilesOtherThan: Set(currentKeptProfiles(id, else: profiles)))
            if !readProfilesForReconcile.isEmpty {
                // Re-check ownership immediately before reconciling; the
                // await inside reconcile cannot reset the snapshot already
                // captured from this authoritative read.
                guard ownsDashboard() else { continue }
                let openItems = needsYou.otherDashboards[id] ?? []
                await reconcileWaitingNotifications(
                    dashboardID: id,
                    profiles: readProfilesForReconcile,
                    items: openItems,
                    profilesAreComplete: everyProfileRead && readProfilesForReconcile.count >= profiles.count,
                    deliveredBefore: readStarted,
                    savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id)
                )
            }
            if farChatDashboardID == id { showWaitingQuestionCards() }
        }
        needsYouWidgetFarReadFailed = failedThisPass
    }

    /// Whether another combined dashboard's wait is the chat on screen's, so
    /// it doesn't banner: a room wait only from a dashboard of this one's
    /// Hermes, since another Hermes' room can share the open room's id
    /// (issue 2631, tested in issue 2655), or from the dashboard whose room
    /// is open in place (`openRoomDashboardID`, no-switch stage 2).
    static func otherDashboardWaitIsOpen(
        _ item: NeedsYouItem,
        sameHermes: () -> Bool,
        isOpenChat: (NeedsYouItem) -> Bool,
        openRoomDashboardID: UUID? = nil
    ) -> Bool {
        let ownRoomOpen = item.dashboardID != nil && item.dashboardID == openRoomDashboardID
        return (item.roomID == nil || ownRoomOpen || sameHermes()) && isOpenChat(item)
    }

    /// A kept dashboard's profiles as last read, a read since the pass
    /// began included; the pass's own list when none is kept.
    private func currentKeptProfiles(_ id: UUID, else profiles: [String]) -> [String] {
        keptDashboardProfiles[id]?.profiles ?? profiles
    }

    /// How long a kept dashboard's profile list stands before a pass reads
    /// it again: a profile made or deleted there shows within this.
    static let keptDashboardProfilesMaxAge: TimeInterval = 300

    /// A kept dashboard's profiles, read through its bridge once per kept
    /// connection and again every few minutes, or at once when `fresh`.
    /// The last list when a read again fails; nil when none could be read.
    func keptDashboardProfileNames(
        _ id: UUID, _ runtime: KeptDashboardRuntime, fresh: Bool = false, now: Date = Date()
    ) async -> [String]? {
        let bridge = ObjectIdentifier(runtime.bridge)
        let last = keptDashboardProfiles[id].flatMap { $0.bridge == bridge ? $0 : nil }
        if !fresh, let last, now.timeIntervalSince(last.at) < Self.keptDashboardProfilesMaxAge { return last.profiles }
        // Kept anew (opened and left again) while the read was out: the
        // list that switch seeded is newer than this read.
        let keptAt = runtime.keptAt
        let response = try? await readKeptDashboardJSON(runtime.bridge, path: "/api/profiles")
        guard keptDashboardRuntimes[id]?.bridge === runtime.bridge else { return last?.profiles }
        // Checked before a failed read falls back: kept anew meanwhile, the
        // seeded list wins over the one this read started from (#3143).
        guard keptDashboardRuntimes[id]?.keptAt == keptAt else { return keptDashboardProfiles[id]?.profiles }
        guard let response else { return last?.profiles }
        let names = (response["profiles"] as? [Any] ?? []).compactMap { value -> String? in
            if let name = value as? String { return name }
            return (value as? [String: Any])?["name"] as? String
        }
        // Hermes always has `default`; an empty list is a degraded reply.
        guard !names.isEmpty else { return last?.profiles }
        let profiles = names.contains("default") ? names : ["default"] + names
        keptDashboardProfiles[id] = (bridge, profiles, now)
        return profiles
    }

    func readKeptDashboardJSON(_ bridge: DashboardTicketBridge, path: String) async throws -> [String: Any] {
        if let keptDashboardJSONReader { return try await keptDashboardJSONReader(bridge, path) }
        return try await bridge.requestJSON(path: path, timeoutMilliseconds: 6_000)
    }

    /// A combined dashboard's badge (all-live stage 4): the first letter of
    /// its name on its color, or its place in the group where two names
    /// start alike (SavedDashboardLabel.badgeLetters). The color is its
    /// place among the combined dashboards in Saved Dashboards order, so no
    /// two in the group share one. Nil outside the group.
    func combinedDashboardBadge(_ id: UUID) -> (letter: String, colorIndex: Int, name: String)? {
        let members = savedDashboardRegistry.dashboards.filter { savedDashboardRegistry.combinedGroupIDs.contains($0.id) }
        guard let index = members.firstIndex(where: { $0.id == id }) else { return nil }
        let names = members.map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (SavedDashboardLabel.badgeLetters(names)[index], index, names[index])
    }

    private func readNeedsYou() async {
        // A pass an earlier one staged goes now, before anything is checked:
        // the widget counts the list when it publishes, so only this pass's
        // own clean end may stage again, and a read that can't go out (no
        // connection, no list on this dashboard yet) stages nothing (issue 4975).
        needsYouWidgetPendingPass = nil
        guard servesNeedsYou else {
            // Not before the plugin's status is known: a count still in its
            // 15 minutes stays until a dashboard without the list says so.
            if notifierPlugin.state != .unknown { clearNeedsYouWidget() }
            // Another combined dashboard's banner stays for its time.
            if !needsYou.items.isEmpty || (needsYou.banner != nil && needsYou.banner?.dashboardID == nil) {
                needsYou.reset(dashboardID: activeDashboardID)
            }
            return
        }
        guard isConnected, let bridge = dashboardTicketBridge else { return }
        let dashboard = activeDashboardID
        let profiles = needsYouProfiles
        // A dashboard switch or sign-out while the pass is out keeps it
        // off the widget, even across A → B → A.
        let widgetGeneration = needsYouWidgetGeneration
        // A failed read keeps that profile's old waits listed: the widget
        // takes only a pass that read them all, so old counts still expire.
        var readEveryProfile = true
        var readProfilesForReconcile: Set<String> = []
        // Reconciliation only judges notifications delivered before this
        // pass's list reads began; a wait alert arriving during the reads is
        // left for the next pass.
        let readStarted = Date()
        // The pass owns this dashboard only while it stays active on the
        // same bridge/generation. A switch, sign-out or reset while any
        // profile read is out supersedes it: it must never apply its old
        // list to the new (or reset) Needs-you store, nor reconcile
        // notifications from it.
        var superseded = false
        func ownsRead() -> Bool {
            NotificationClear.readIsStillCurrent(
                isSceneActive: isSceneActive,
                dashboardMatches: dashboard == activeDashboardID,
                runtimeMatches: dashboardTicketBridge === bridge
                    && needsYouWidgetGeneration == widgetGeneration,
                superseded: superseded
            )
        }
        for profile in profiles {
            // Off screen: keep what shows and stop before the next profile.
            guard isSceneActive else { return }
            guard ownsRead() else { superseded = true; break }
            let path = DashboardPath.withProfile(NeedsYouStore.path, profile: profile)
            let response = try? await bridge.requestJSON(path: path, timeoutMilliseconds: 6_000)
            // A dashboard switch while the read was out (or a failed read
            // after one): not this one's.
            guard ownsRead() else { superseded = true; break }
            guard let response else {
                readEveryProfile = false
                continue
            }
            // An answer with no list (an error body) is a failed read.
            guard let read = NeedsYouItem.items(listed: response, profile: profile, installationID: PushNotificationService.shared.installationID) else {
                readEveryProfile = false
                continue
            }
            needsYou.apply(read, profile: profile, dashboardID: dashboard) { [weak self] item in
                self?.isOpenChat(item) ?? false
            }
            readProfilesForReconcile.insert(profile)
            takeBackQuestionCardsNoLongerListed(profile: profile)
        }
        guard ownsRead() else { return }
        needsYou.forget(profilesOtherThan: Set(needsYouProfiles))
        showWaitingQuestionCards()
        let openItems = needsYou.items
        guard ownsRead() else { return }
        await reconcileWaitingNotifications(
            dashboardID: dashboard,
            profiles: readProfilesForReconcile,
            items: openItems,
            profilesAreComplete: readEveryProfile,
            deliveredBefore: readStarted
        )
        // The widget takes the pass once the other combined dashboards'
        // reads beside it end (refreshNeedsYou).
        if readEveryProfile, ownsRead() {
            needsYouWidgetPendingPass = (dashboard, widgetGeneration)
        }
    }

    /// Draws a listed question's card in the chat on screen when it has
    /// none (issue 2556). Hermes draws no card when the turn runs in
    /// another Hermes process than the one Conduit is attached to (a
    /// scheduled job's turn in a Bot Chat), and the plugin's card reached
    /// the chat only from a tapped notification, which an open Conduit
    /// never gets. The card is the notification's, answered through the
    /// relay; Hermes' own card waiting on the same question, or the same
    /// card already there (answered too), keeps it out: one question is one
    /// card. An older card of Hermes', answered or run out, that asked the
    /// same thing doesn't: the question asked again needs its card.
    func showWaitingQuestionCards() {
        let targetDashboard = farChatDashboardID ?? activeDashboardID
        let list = farChatDashboardID.map { needsYou.otherDashboards[$0] ?? [] } ?? needsYou.items
        guard list.contains(where: { $0.card != nil }),
              // A transcript still being restored takes it afterwards.
              chatResumeRestorationRequest == nil,
              let openID = activeSessionId, !openID.isEmpty else { return }
        for item in list where item.roomID == nil {
            guard let card = item.card,
                  let key = Self.pendingDecisionEvictionKey(for: card),
                  let pushed = Self.notificationClarifyActivity(for: card),
                  !needsYou.cardsHermesDrew.contains(pushed.requestId),
                  isOpenChat(item) else { continue }
            // Its answer goes through the relay, sealed for the profile's
            // pairing like a notification's: the card came from no push
            // that named its gateway (issue 2683). Kept for a card already
            // drawn too, one restored at relaunch included: whether its
            // answer may go unsealed is worked out at the send, and one
            // with no key here while the profile has one under another
            // gateway is refused (Eric, 2026-11-18, issue 2692).
            retainNeedsYouRelayGateway(for: item, on: targetDashboard)
            if let existingIndex = messages.firstIndex(where: { SessionPresentationCache.decisionKey(for: $0) == key }) {
                // Notifier #1472 (`redact on`): a push-delivered clarify card
                // may hold redacted placeholder text and omit choices/multi_select.
                // When `/waiting` arrives with the full unredacted card for the
                // same decision key, replace both the cached copy and the
                // in-memory message (or retire it if Hermes' own live card
                // already holds the question).
                guard let existing = messages[existingIndex].clarify,
                      Self.shouldUpgradePendingClarify(existing, with: pushed) else { continue }
                if Self.hermesCardHoldsQuestion(pushed, in: messages) {
                    onChatRuntimeNow {
                        needsYou.noteHermesDrewCard(for: pushed.requestId)
                        let openIDs = presentationCacheSessionIDs(for: openID)
                        let profile = presentationProfile(for: openID)
                        sessionPresentationCache.removePendingDecision(
                            key: key,
                            profile: profile,
                            sessionIDs: item.sessionIDs + openIDs
                        )
                        messages.removeAll { SessionPresentationCache.decisionKey(for: $0) == key }
                    }
                    continue
                }
                onChatRuntimeNow {
                    let openIDs = presentationCacheSessionIDs(for: openID)
                    let profile = presentationProfile(for: openID)
                    recordNotificationDecision(
                        card,
                        sessionIDs: item.sessionIDs + openIDs,
                        cacheSessionIDs: openIDs,
                        profile: profile
                    )
                    needsYou.noteDrewCard(.init(requestID: pushed.requestId, profile: item.profile, decisionKey: key,
                                                presentationProfile: profile, cacheSessionIDs: openIDs,
                                                dashboardID: targetDashboard))
                    if let idx = messages.firstIndex(where: { SessionPresentationCache.decisionKey(for: $0) == key }),
                       let current = messages[idx].clarify,
                       Self.shouldUpgradePendingClarify(current, with: pushed) {
                        let existingMessage = messages[idx]
                        messages[idx] = ChatMessage(
                            id: existingMessage.id,
                            role: .clarify,
                            content: pushed.displayQuestion,
                            timestamp: existingMessage.timestamp,
                            clarify: pushed
                        )
                    }
                }
                continue
            }
            if Self.hermesCardHoldsQuestion(pushed, in: messages) {
                // Its answer leaves the wait listed until the next read.
                needsYou.noteHermesDrewCard(for: pushed.requestId)
                continue
            }
            onChatRuntimeNow {
                let openIDs = presentationCacheSessionIDs(for: openID)
                let profile = presentationProfile(for: openID)
                recordNotificationDecision(
                    card,
                    sessionIDs: item.sessionIDs + openIDs,
                    cacheSessionIDs: openIDs,
                    profile: profile
                )
                needsYou.noteDrewCard(.init(requestID: pushed.requestId, profile: item.profile, decisionKey: key,
                                            presentationProfile: profile, cacheSessionIDs: openIDs,
                                            dashboardID: targetDashboard))
                messages = sessionPresentationCache.merge(
                    messages,
                    profile: profile,
                    sessionIDs: openIDs,
                    includePendingClarifications: true
                )
            }
        }
    }

    /// Hermes' own card `answered` took this iPhone's answer: a listed
    /// question it asks is that card's, so the row's copy stays out, and one
    /// already drawn, unanswered, goes. The plugin names the wait until its
    /// clarify call returns, so a read just after the answer would otherwise
    /// draw the answered question again, and a read made while Hermes' card
    /// was still waiting may never have noted it (one made while the chat
    /// was being restored, notifier#965).
    func keepQuestionCopiesOut(answeredOn answered: ClarifyActivity) {
        guard !answered.requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix) else { return }
        // Only the open chat's waits: the answered card is in it, and the
        // same words asked in another chat are another question.
        let list = farChatDashboardID.map { needsYou.otherDashboards[$0] ?? [] } ?? needsYou.items
        for item in list where item.roomID == nil && isOpenChat(item) {
            guard let card = item.card,
                  let pushed = Self.notificationClarifyActivity(for: card),
                  Self.pushCardSupersededBy(pushed, live: answered) else { continue }
            needsYou.noteHermesDrewCard(for: pushed.requestId)
        }
        removePushCardsSuperseded(by: answered)
    }

    /// Takes back the question cards drawn from `profile`'s rows whose
    /// waits its list no longer names (issue 2828): the plugin forgets a
    /// wait it gives up, the question run out or answered elsewhere, and
    /// the relay refuses a late answer. The question isn't lost: its clarify
    /// call ends with the wait, and Hermes' own record of it comes into the
    /// chat as a finished card (`ClarifyActivity.historyRecord`), with its
    /// choices and Answer in a message once it ran out (issue 2850), so
    /// keeping this copy would draw it twice. Still unanswered only: a card this
    /// iPhone answered keeps its answer. Its saved copy goes too, so a
    /// reopen within the day doesn't bring it back over Hermes' own record.
    func takeBackQuestionCardsNoLongerListed(profile: String, dashboardID: UUID? = nil) {
        let updatesOpenTranscript = (dashboardID ?? dashboardIDOnScreen) == (farChatDashboardID ?? dashboardIDOnScreen)
        for drawn in needsYou.takeCardsNoLongerListed(profile: profile, dashboardID: dashboardID) {
            sessionPresentationCache.removePendingDecision(
                key: drawn.decisionKey,
                profile: drawn.presentationProfile,
                sessionIDs: drawn.cacheSessionIDs
            )
            guard updatesOpenTranscript else { continue }
            let isDrawn = { (message: ChatMessage) in
                SessionPresentationCache.decisionKey(for: message) == drawn.decisionKey
                    && SessionPresentationCache.pendingDecisionKey(for: message) != nil
            }
            if messages.contains(where: isDrawn) { messages.removeAll(where: isDrawn) }
        }
    }

    private func retainNeedsYouRelayGateway(for item: NeedsYouItem, on dashboardID: UUID?) {
        guard let card = item.card,
              let pushed = Self.notificationClarifyActivity(for: card),
              let gatewayID = needsYouCardGatewayID(item) else { return }
        PushNotificationService.shared.retainRelayGatewayID(
            gatewayID, forRequestID: pushed.requestId,
            sealContext: .init(gatewayID: gatewayID, dashboardID: dashboardID, profile: item.profile)
        )
    }

    /// The relay gateway a question's card drawn from its row answers
    /// through: the one the row's list named, else the profile's pairing
    /// key on this iPhone, else the gateway the host last reported for it.
    func needsYouCardGatewayID(_ item: NeedsYouItem) -> String? {
        let notifications = PushNotificationService.shared
        let dashboardID = item.dashboardID ?? activeDashboardID
        return Self.needsYouCardGatewayID(
            listed: item.relayGatewayID,
            dashboardID: dashboardID,
            profile: item.profile,
            installationID: notifications.installationID,
            records: PushNotificationService.e2eKeyStore.records(),
            reported: dashboardID.flatMap { reportedRelayGatewayID(of: $0, profile: item.profile) }
        )
    }

    nonisolated static func needsYouCardGatewayID(
        listed: String?,
        dashboardID: UUID?,
        profile: String,
        installationID: String?,
        records: [E2EKeyRecord],
        reported: String?
    ) -> String? {
        if let listed, !listed.isEmpty { return listed }
        // An older plugin's list names none: a key this iPhone holds for
        // the profile names its gateway, so an encrypted pairing never
        // gets a plaintext answer.
        let keyed = records
            .filter { record in
                record.installationID == installationID && record.retiredAt == nil
                    && record.dashboardID == dashboardID?.uuidString
                    && record.profile.map { profilesMatch($0, profile) } == true
            }
            .max { $0.createdAt < $1.createdAt }
        return keyed?.gatewayID ?? reported
    }

    /// Whether a row-drawn card's answer must be sealed though this iPhone
    /// holds no key for `gatewayID`: it holds a current one for the profile
    /// on this dashboard under another gateway, so the pairing changed since
    /// (re-paired elsewhere, or a key not handed over yet), and plaintext
    /// would reach the relay only for the plugin to refuse it (issue 2692).
    nonisolated static func needsYouCardMustSeal(
        gatewayID: String,
        dashboardID: UUID?,
        profile: String,
        installationID: String?,
        records: [E2EKeyRecord]
    ) -> Bool {
        guard NotificationE2E.currentRecord(gatewayID: gatewayID, installationID: installationID, records: records) == nil else {
            return false
        }
        return records.contains { record in
            record.installationID == installationID && record.retiredAt == nil
                && record.gatewayID != gatewayID
                && record.dashboardID == dashboardID?.uuidString
                && record.profile.map { profilesMatch($0, profile) } == true
        }
    }

    /// Reads while Conduit is on screen, every `pollInterval` seconds. The
    /// root view runs it; it ends with its task.
    func runNeedsYouPoll() async {
        while !Task.isCancelled {
            if isSceneActive { await refreshNeedsYou(force: false) }
            try? await Task.sleep(for: .seconds(PollCadence.stretched(NeedsYouStore.pollInterval, by: deviceConditions())))
        }
    }

    /// A terminal decision or a scoped clear is a hint to read the host's
    /// list now, never permission to hide a row: the next approval can ask
    /// in the same chat. The screen's coalescer also reads kept dashboards.
    /// Capture its ownership before launching, so a queued hint from an
    /// observed switch or reset cannot start a read on its replacement.
    func scheduleNeedsYouRefreshAfterDecision() {
        let screen = runtimeOnScreen
        // An unknown plugin status is not an authoritative "no list". Let
        // the ordinary foreground recovery read once the connection is ready.
        guard isSceneActive else { return }
        guard screen.isConnected, screen.notifierPlugin.state != .unknown,
              let bridge = screen.dashboardTicketBridge else {
            // The hint may be about another combined dashboard, which is
            // read through its own connection whatever this one's state.
            Task { @MainActor [weak self] in
                guard let self, self.isSceneActive else { return }
                self.combinedDashboardWaitsForced = true
                await self.refreshOtherCombinedDashboards()
                self.publishPendingNeedsYouWidgetPass()
            }
            return
        }
        let dashboard = dashboardIDOnScreen
        let generation = needsYouWidgetGeneration
        Task { @MainActor [weak self, weak screen] in
            guard let self, let screen, self.isSceneActive, screen.isConnected,
                  screen.notifierPlugin.state != .unknown,
                  self.runtimeOnScreen === screen, self.dashboardIDOnScreen == dashboard,
                  screen.dashboardTicketBridge === bridge,
                  self.needsYouWidgetGeneration == generation else { return }
            await self.actAcrossAwaits(onRuntime: screen) { await self.refreshNeedsYou() }
        }
    }

    /// A push arrived while Conduit is on screen: a new wait reads now, so
    /// its banner shows with the push instead of on the next tick.
    func noteNeedsYouPush() {
        Task { @MainActor [weak self] in await self?.refreshNeedsYou() }
    }

    /// Whether a wait is in the chat on screen, whose card is there (a
    /// question's drawn from its row when Hermes drew none), or in
    /// the group room on screen, whose card answers it (issue 2064).
    func isOpenChat(_ item: NeedsYouItem) -> Bool {
        if let roomID = item.roomID {
            // A linked room's copy is another host's room, whatever its id.
            guard let surface = activeRoomSurface, surface.copy == nil, surface.room.roomID == roomID else { return false }
            // Another combined dashboard's room can be open in place under
            // the same id: the wait's is open when it's its dashboard's, or
            // one of that Hermes' (one Hermes saved twice, issue 2631).
            let dashboard = item.dashboardID ?? dashboardIDOnScreen
            guard surface.dashboardID != dashboard else { return true }
            let hermes = combinedHermesGroups
            return hermes[surface.dashboardID] != nil && hermes[surface.dashboardID] == hermes[dashboard]
        }
        let openDashboard = farChatDashboardID ?? dashboardIDOnScreen
        let waitDashboard = item.dashboardID ?? dashboardIDOnScreen
        if openDashboard != waitDashboard {
            let hermes = combinedHermesGroups
            guard hermes[openDashboard] != nil, hermes[openDashboard] == hermes[waitDashboard] else { return false }
        }
        // A Bot Chat's own profile, not the strip's selected one.
        guard profilesMatch(item.profile, conversationIdentityProfile),
              let active = activeSessionId, !active.isEmpty else { return false }
        let includeCronRuns = farChatDashboardID == nil
        let own = onChatRuntimeValue(unreachable: Set([active])) {
            chatOwnSessionIDs(for: active, includingCronRuns: includeCronRuns).union([active])
        }
        return item.sessionIDs.contains(where: own.contains)
    }

    /// Whether tapping `item` switches the whole dashboard rather than
    /// opening in place on a kept runtime.
    func needsYouOpensViaSwitch(_ item: NeedsYouItem) -> Bool {
        guard let dashboardID = item.dashboardID, dashboardID != activeDashboardID else { return false }
        if item.roomID != nil { return keptRuntimeOpeningRoomsInPlace(dashboardID) == nil }
        return !isOpenChat(item) && farNeedsYouInPlacePlan(item, in: dashboardID) == nil
    }

    private enum FarNeedsYouPlan {
        case botChat(BotProfile)
        case listedChat(SessionSummary)
        case unlistedChat
    }

    private func farNeedsYouBot(for item: NeedsYouItem, in dashboardID: UUID, ids: Set<String>) -> BotProfile? {
        if let bot = farBot(named: ids, in: dashboardID) { return bot }
        let registry = keptDashboardRuntimes[dashboardID]?.runtime.botChatSessionProfiles ?? [:]
        guard let name = ids.sorted().lazy.compactMap({ registry[$0] }).first else { return nil }
        return Self.linkedBot(named: name, in: farBotRoster(in: dashboardID))
    }

    private func farNeedsYouListedRow(for item: NeedsYouItem, in dashboardID: UUID, ids: Set<String>) -> SessionSummary? {
        let listed = combinedDashboardChats[dashboardID]?.sessions ?? []
        return listed.first { row in
            !ids.isDisjoint(with: SessionContentSearch.identities(of: row))
                && profilesMatch(row.profile ?? "default", item.profile)
        }
    }

    private func farNeedsYouInPlacePlan(_ item: NeedsYouItem, in dashboardID: UUID) -> FarNeedsYouPlan? {
        guard item.roomID == nil,
              dashboardID != dashboardIDOnScreen, isInCombinedGroup(dashboardID),
              let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected,
              combinedDashboardBots[dashboardID] != nil || !kept.runtime.botRoster.isEmpty else { return nil }
        let rawIDs = Set(item.sessionIDs.filter { !$0.isEmpty })
        let ids = Set(item.sessionIDs.compactMap(ChatScrollIdentityNormalization.sessionID))
        let pulseHomes = farPulseHomes(in: dashboardID)
        guard !rawIDs.isEmpty, !ids.isEmpty,
              rawIDs.isDisjoint(with: pulseHomes), ids.isDisjoint(with: pulseHomes) else { return nil }
        if let bot = farNeedsYouBot(for: item, in: dashboardID, ids: ids),
           farBotChatRuntime(in: dashboardID) != nil {
            return .botChat(bot)
        }
        guard combinedDashboardPulse[dashboardID] != nil || !pulseHomes.isEmpty else { return nil }
        let clientProfile = kept.client.profile ?? "default"
        if let row = farNeedsYouListedRow(for: item, in: dashboardID, ids: ids) {
            guard !isFarBotChat(row, in: dashboardID) else { return nil }
            let targetProfile = row.profile ?? "default"
            guard profilesMatch(clientProfile, targetProfile) || kept.client.canHandOffSocket else { return nil }
            return .listedChat(row)
        }
        guard profilesMatch(clientProfile, item.profile) || kept.client.canHandOffSocket else { return nil }
        return .unlistedChat
    }

    @discardableResult
    private func openFarNeedsYouInPlace(_ item: NeedsYouItem, in dashboardID: UUID) -> Bool {
        guard let plan = farNeedsYouInPlacePlan(item, in: dashboardID),
              let primaryID = item.sessionIDs.first(where: { !$0.isEmpty }) else { return false }
        let secondaryID = item.sessionIDs.dropFirst().first(where: { !$0.isEmpty }) ?? primaryID
        let unavailable = AppLocalization.string("Couldn't open that chat. Try again.")
        let reveal: NeedsYouReveal? = item.revealsCard ? NeedsYouReveal(opening: primaryID) : nil
        switch plan {
        case .botChat(let bot):
            let target = ConduitNotificationTarget(
                profile: bot.name,
                sessionId: secondaryID,
                durableSessionID: primaryID,
                dashboardID: dashboardID,
                type: item.revealsCard ? (item.kind == .approval ? "approval.needed" : "input.needed") : nil,
                decision: nil
            )
            retainNeedsYouRelayGateway(for: item, on: dashboardID)
            errorMessage = nil
            pendingNeedsYouReveal = reveal
            dismissSidebarDrawer(opening: true)
            let hold = takeChatListHoldForFarOpen()
            let viewport = chatViewportTransitionGeneration, roomEpoch = groupRoomEpoch
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.chatViewportTransitionGeneration == viewport,
                      self.groupRoomEpoch == roomEpoch else {
                    if let reveal, self.pendingNeedsYouReveal?.opening == reveal.opening {
                        self.pendingNeedsYouReveal = nil
                    }
                    // A newer navigation owns what shows next; a room that
                    // opened or went meanwhile doesn't, so the chat the
                    // list closed over shows again now (#4649's review).
                    if self.chatViewportTransitionGeneration == viewport {
                        self.releaseFarOpenHold(after: nil, hold: hold)
                    }
                    return
                }
                guard let outcome = await self.openFarBotChatNotification(target, of: bot, in: dashboardID) else {
                    if let reveal, self.pendingNeedsYouReveal?.opening == reveal.opening {
                        self.pendingNeedsYouReveal = nil
                    }
                    self.releaseFarOpenHold(after: nil, hold: hold)
                    if self.errorMessage == nil {
                        self.showChatOpenFailure(unavailable, sessionIDs: Self.notificationRouteChatIDs(target))
                    }
                    return
                }
                if outcome == .opened {
                    self.showWaitingQuestionCards()
                } else {
                    if let reveal, self.pendingNeedsYouReveal?.opening == reveal.opening {
                        self.pendingNeedsYouReveal = nil
                    }
                    self.releaseFarOpenHold(after: outcome, hold: hold)
                    if outcome == .retry {
                        self.publishNotificationRouteFailure(for: target)
                    }
                }
            }
            return true

        case .listedChat(let row):
            guard let open = startFarChatOpen(row, in: dashboardID, prepare: { [weak self] in
                self?.retainNeedsYouRelayGateway(for: item, on: dashboardID)
            }, onFailure: { [weak self] sessionWasNotFound in
                guard let self else { return }
                self.showChatOpenFailure(Self.linkedSessionFailureMessage(
                    current: self.errorMessage,
                    sessionWasNotFound: sessionWasNotFound,
                    unavailable: unavailable
                ), sessionIDs: Set(SessionContentSearch.identities(of: row)))
            }) else { return false }
            ensureKeptPluginReport(for: dashboardID)
            errorMessage = nil
            pendingNeedsYouReveal = reveal
            dismissSidebarDrawer(opening: true)
            awaitFarNeedsYouChatOpen(open, reveal: reveal)
            return true

        case .unlistedChat:
            guard let runtime = keptRuntime(dashboardID, on: item.profile) else { return false }
            ensureKeptPluginReport(for: dashboardID)
            widgetLaunchCoordinator.supersede()
            errorMessage = nil
            pendingNeedsYouReveal = reveal
            dismissSidebarDrawer(opening: true)
            let open = act(onRuntime: runtime) {
                retainNeedsYouRelayGateway(for: item, on: dashboardID)
                return requestOpenSession(primaryID, onFailure: { [weak self] sessionWasNotFound in
                    guard let self else { return }
                    self.showChatOpenFailure(Self.linkedSessionFailureMessage(
                        current: self.errorMessage,
                        sessionWasNotFound: sessionWasNotFound,
                        unavailable: unavailable
                    ), sessionIDs: Set(item.sessionIDs.filter { !$0.isEmpty }))
                })
            }
            awaitFarNeedsYouChatOpen(open, reveal: reveal)
            return true
        }
    }

    private func awaitFarNeedsYouChatOpen(
        _ open: Task<Bool, Never>,
        reveal: NeedsYouReveal?
    ) {
        Task { @MainActor [weak self] in
            let opened = await open.value
            guard let self else { return }
            if opened {
                self.showWaitingQuestionCards()
            } else if let reveal, self.pendingNeedsYouReveal == reveal {
                self.pendingNeedsYouReveal = nil
            }
        }
    }

    /// Opens the waiting chat in its profile and scrolls to its card. In
    /// the chat on screen it only scrolls.
    func openNeedsYou(_ item: NeedsYouItem) {
        needsYou.dismissBanner(item)
        // Another combined dashboard's group chat opens in place on its own
        // runtime, as its tile does, with no switch (during a call too).
        if let dashboardID = item.dashboardID, dashboardID != activeDashboardID,
           let roomID = item.roomID, let runtime = keptRuntimeOpeningRoomsInPlace(dashboardID) {
            dismissSidebarDrawer()
            // The chat already open counts as one that opened fine.
            guard !isOpenChat(item) else { clearChatOpenFailure(); return }
            let viewport = chatViewportTransitionGeneration, roomEpoch = groupRoomEpoch
            Task { @MainActor [weak self] in
                guard let self, await self.readyKeptRuntimeForRooms(runtime, dashboardID) else { return }
                // A chat or room opened since the tap owns the screen.
                guard self.chatViewportTransitionGeneration == viewport, self.groupRoomEpoch == roomEpoch else { return }
                let outcome = await self.actAcrossAwaits(onRuntime: runtime) { await self.openNotificationRoom(roomID) }
                self.closeFarRoomIfLetGo(runtime, dashboardID)
                guard outcome == .retry, self.chatViewportTransitionGeneration == viewport,
                      self.groupRoomEpoch == roomEpoch else { return }
                self.showChatOpenFailure(AppLocalization.string("Couldn't open that chat. Try again."))
            }
            return
        }
        // Another combined dashboard's chat or Bot Chat: open in place on
        // its kept runtime when live and its bots are read; only a dashboard
        // whose kept connection was let go or lacks those reads still switches.
        if let dashboardID = item.dashboardID, dashboardID != activeDashboardID {
            if item.roomID == nil, isOpenChat(item), !openChatOpenFailed {
                pendingNeedsYouReveal = item.revealsCard ? NeedsYouReveal(opening: activeSessionId) : nil
                dismissSidebarDrawer()
                if activeRoomSurface != nil { closeGroupRoom() }
                clearChatOpenFailure()
                return
            }
            if openFarNeedsYouInPlace(item, in: dashboardID) { return }
            guard !refusesCombinedSwitchDuringCall(to: dashboardID) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Open as soon as its sync settles, as its bots do.
                await self.switchToCombinedDashboardUntilSettled(dashboardID)
                guard self.activeDashboardID == dashboardID else { return }
                var own = item
                own.dashboardID = nil
                self.openNeedsYou(own)
            }
            return
        }
        if let roomID = item.roomID {
            // A wait in a group room this Hermes hosts: the room opens (in
            // any profile, since rooms are the dashboard's) with its card.
            dismissSidebarDrawer()
            guard !isOpenChat(item) else { clearChatOpenFailure(); return }
            let viewport = chatViewportTransitionGeneration, roomEpoch = groupRoomEpoch, dashboardID = activeDashboardID
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A chat, room or dashboard opened since the tap owns the screen.
                let owned = {
                    self.chatViewportTransitionGeneration == viewport && self.groupRoomEpoch == roomEpoch
                        && self.activeDashboardID == dashboardID
                }
                guard owned() else { return }
                // Offline, or Hermes' rooms not read yet: say so, as a chat's
                // open does, unless something opened meanwhile.
                guard await self.openNotificationRoom(roomID) == .retry, owned() else { return }
                self.showChatOpenFailure(AppLocalization.string("Couldn't open that chat. Try again."))
            }
            return
        }
        guard let sessionID = item.sessionIDs.first else { return }
        // A chat whose open failed isn't open: the tap opens it again,
        // rather than leaving it on its error until another chat is opened
        // first.
        let isOpen = isOpenChat(item) && !openChatOpenFailed
        // Another profile's chat doesn't open during a call (it says so),
        // so nothing waits to scroll.
        let refused = !isOpen && !profilesMatch(item.profile, activeProfile) && isCallEndingProfileSwitch
        // A question asked past its turn, or a workstream waiting on its own, has no card in its chat to scroll to:
        // the chat just opens.
        if !item.revealsCard {
            // Nor does an earlier wait's reveal scroll it to another card,
            // unless this open is refused and that chat still opens.
            if !refused { pendingNeedsYouReveal = nil }
        } else if !refused {
            // The open chat names itself, so a switch away never takes its reveal.
            pendingNeedsYouReveal = NeedsYouReveal(opening: isOpen ? activeSessionId : sessionID)
        }
        // The Chats list, or a group room, may cover even the open chat:
        // it comes forward.
        dismissSidebarDrawer(opening: !isOpen)
        if isOpen, activeRoomSurface != nil { closeGroupRoom() }
        guard !isOpen else { clearChatOpenFailure(); return }
        openAppLink(.session(id: sessionID, profile: item.profile))
    }

    /// Whether the transcript on screen is the chat a reveal waits for.
    func isShowingChat(for reveal: NeedsYouReveal) -> Bool {
        guard let opening = reveal.opening else { return true }
        guard let active = activeSessionId, !active.isEmpty else { return false }
        let includeCronRuns = farChatDashboardID == nil
        let own = onChatRuntimeValue(unreachable: Set([active])) {
            chatOwnSessionIDs(for: active, includingCronRuns: includeCronRuns).union([active])
        }
        return own.contains(opening)
    }
}

extension AppState {
    /// What a live call is told about the questions its bot asked that
    /// wait past their turn (plugin 0.189.0+), from the Needs you list:
    /// the user hears them when they ask what waits on them, and answers by
    /// voice. The answer goes to Hermes as a request, whose spoken turn
    /// records it for the chat that asked (plugin 0.191.0+). Empty when
    /// none waits for `profile`.
    func liveAskedQuestionsInstructions(profile: String? = nil) -> String {
        // The call's own profile, whose Hermes takes its requests and so the
        // answer: it keeps through a switch of the screen's chat.
        let bot = profile ?? voiceCallProfile
        // A plugin that can't record a spoken answer isn't asked for one.
        guard notifierPlugin.recordsSpokenQuestionAnswers else { return "" }
        return Self.askedQuestionsBlock(
            needsYou.items.filter { Self.profilesMatch($0.profile, bot) }.compactMap(\.asked)
        )
    }

    /// The same for a Watch call, which can start with no phone screen, so
    /// the list may be hours old or never read (it reads only on screen):
    /// it reads the profile's list once itself, briefly, and falls back to
    /// what was read before when that fails. A plugin whose status hasn't
    /// loaded yet (a cold launch) is asked for it first, since only 0.191.0+
    /// records the answer (issue 2985); one that reports no list isn't read.
    func liveAskedQuestionsInstructionsReading(profile: String) async -> String {
        // Its version decides whether a spoken answer is recorded (issue
        // 2985): on a cold start it's read first.
        if case .unknown = notifierPlugin.state { await refreshNotifierPluginStatusOnce() }
        guard notifierPlugin.recordsSpokenQuestionAnswers else { return "" }
        guard notifierPlugin.mightSupport(NeedsYouStore.capability), let bridge = dashboardTicketBridge else {
            return liveAskedQuestionsInstructions(profile: profile)
        }
        let path = DashboardPath.withProfile(NeedsYouStore.path, profile: profile)
        guard let response = try? await bridge.requestJSON(path: path, timeoutMilliseconds: 3_000),
              let read = NeedsYouItem.items(listed: response, profile: profile,
                                            installationID: PushNotificationService.shared.installationID)
        else { return liveAskedQuestionsInstructions(profile: profile) }
        return Self.askedQuestionsBlock(read.compactMap(\.asked))
    }

    /// The block itself, oldest first; at most `askedQuestionsSpoken` of them.
    nonisolated static func askedQuestionsBlock(_ asked: [BotWorkCoordination.Item]) -> String {
        let open = asked.filter { $0.status == "open" }.sorted { $0.at < $1.at }.prefix(askedQuestionsSpoken)
        guard !open.isEmpty else { return "" }
        let lines = open.map { question -> String in
            var line = "- \(question.id): «\(question.text.trimmingCharacters(in: .whitespacesAndNewlines))»"
            if !question.choices.isEmpty {
                line += " Choices: «" + question.choices.joined(separator: "», «") + "»."
            } else if !question.answersInWords {
                line += " A yes or no."
            }
            if !question.recommended.isEmpty { line += " Hermes recommends «\(question.recommended)»." }
            return line
        }
        return "\n\nQuestions Hermes asked the user that still wait on their answer (on their Needs you list):\n"
            + lines.joined(separator: "\n")
            + "\nSay them when the user asks what's waiting on them, reading the choices out. When they answer one, "
            + "send their answer to Hermes as a request that names its id, like \"My answer to P7: <what they said>\": "
            + "Hermes records it, and the chat that asked acts on it."
    }

    nonisolated static let askedQuestionsSpoken = 5
}
