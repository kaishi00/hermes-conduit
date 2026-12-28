//
//  AppState+Artifacts.swift
//  Conduit
//
//  The Artifacts screens: what a profile's chats produced, listed by the
//  host's notifier plugin, opened in the viewers chats already use, and
//  "Show in chat", which scrolls the chat to the message it came from.
//

import Foundation

/// A message to scroll to once its chat's transcript has it.
struct ArtifactReveal: Equatable {
    /// Hermes' `messages.id`.
    let messageID: Int
    /// The chat being opened for it; nil when it's in the open chat. Until
    /// that chat is the active one, the transcript is still the old chat's.
    let opening: String?
    let expires: Date

    init(messageID: Int, opening: String? = nil, now: Date = Date()) {
        self.messageID = messageID
        self.opening = opening
        // A chat that takes longer to open (or never shows the row, an old
        // part of a long history) doesn't jump later, out of nowhere.
        self.expires = now.addingTimeInterval(20)
    }

    /// The row to show: the message itself, else the last one before it (a
    /// tool call is split off its message and keeps no id of its own).
    static func rowID(for messageID: Int, in messages: [ChatMessage]) -> String? {
        var before: ChatMessage?
        for message in messages {
            guard let rowId = message.rowId else { continue }
            if rowId == messageID { return message.id }
            if rowId < messageID, rowId >= (before?.rowId ?? Int.min) { before = message }
        }
        return before?.id
    }
}

extension AppState {
    /// Whether the host's notifier plugin lists artifacts.
    var supportsArtifacts: Bool {
        notifierPlugin.reports(ArtifactsClient.capability)
    }

    /// The plugin a list's feed is read through, and whether its dashboard
    /// is connected: a far chat's own dashboard's (another combined
    /// dashboard's chat open in place), else the one on screen's.
    func artifactsHost(for scope: ArtifactScope) -> (plugin: NotifierPluginStatus, isConnected: Bool) {
        switch scope {
        case .chat(_, let far?) where far.dashboardID != activeDashboardID:
            guard let runtime = runtime(for: far.dashboardID) else { return (NotifierPluginStatus(), false) }
            return (runtime.notifierPlugin, runtime.isConnected)
        case .bot(_, let far?) where far != activeDashboardID:
            guard let runtime = runtime(for: far) else { return (NotifierPluginStatus(), false) }
            return (runtime.notifierPlugin, runtime.isConnected)
        default:
            return (notifierPlugin, isConnected)
        }
    }

    /// Whether a list's feed is the dashboard on screen's: only then does
    /// it offer Saved (pins are that dashboard's) or ask for its plugin's
    /// status again.
    func artifactsHostIsOnScreen(_ scope: ArtifactScope) -> Bool {
        switch scope {
        case .chat(_, let far?): return far.dashboardID == activeDashboardID
        case .bot(_, let far?): return far == activeDashboardID
        default: return true
        }
    }

    var artifactsClient: ArtifactsClient {
        ArtifactsClient(request: { [weak self] path in
            guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            // A long history takes the host a moment to read.
            return try await bridge.requestJSON(path: path, timeoutMilliseconds: 30_000)
        })
    }

    /// The client a store's list is read with: another combined
    /// dashboard's through its kept connection, while it has one.
    func artifactsClient(for source: ArtifactSource) -> ArtifactsClient {
        guard let id = source.dashboardID else { return artifactsClient }
        return ArtifactsClient(request: { [weak self] path in
            guard let self, id != self.activeDashboardID,
                  let bridge = self.keptDashboardRuntimes[id]?.bridge else { throw DashboardTicketBridgeError.notReady }
            if let reader = self.keptDashboardJSONReader { return try await reader(bridge, path) }
            return try await bridge.requestJSON(path: path, timeoutMilliseconds: 30_000)
        })
    }

    /// Where an artifact's file is read: another combined dashboard's
    /// through its kept connection, another profile's (a bot's) as that
    /// profile, else as the profile in use.
    func artifactMediaResolver(for item: ArtifactItem) -> GatewayMediaDataURLResolver {
        if let dashboard = item.dashboardID {
            return keptGatewayMediaResolver(dashboardID: dashboard, profile: item.otherProfile ?? "default")
        }
        return item.otherProfile.map { gatewayMediaResolver(for: $0) } ?? gatewayMediaResolver
    }

    /// Where another combined dashboard's artifact files are read: its kept
    /// connection, as that profile.
    func keptGatewayMediaResolver(dashboardID: UUID, profile: String) -> GatewayMediaDataURLResolver {
        let key = "\(dashboardID.uuidString)|\(profile)"
        if let cached = keptGatewayMediaResolvers[key] { return cached }
        let resolver = GatewayMediaDataURLResolver(appState: self, profile: profile, keptDashboardID: dashboardID)
        keptGatewayMediaResolvers[key] = resolver
        return resolver
    }

    /// The other combined dashboards whose artifacts All lists: kept
    /// connected, in Saved Dashboards order, one Hermes saved twice once
    /// (as Bots Home shows its bots), each with its profiles as last read.
    var otherCombinedArtifactDashboards: [(id: UUID, name: String, profiles: [String])] {
        guard isInCombinedGroup(activeDashboardID) else { return [] }
        // A copy is left out only for a twin that's listed itself: on
        // screen, or kept connected. With that one's connection dropped,
        // this copy lists the Hermes (#2644 review).
        // One Hermes by what the lists share, bots or none (issue 2741):
        // the one on screen keeps it, else the first in Saved Dashboards.
        let hermes = combinedHermesGroups
        let order = savedDashboardRegistry.dashboards.map(\.id)
        func listsItFirst(_ other: UUID, before id: UUID) -> Bool {
            guard other != id, hermes[other] != nil, hermes[other] == hermes[id] else { return false }
            if other == activeDashboardID { return true }
            guard keptDashboardRuntimes[other] != nil, id != activeDashboardID else { return false }
            return (order.firstIndex(of: other) ?? .max) < (order.firstIndex(of: id) ?? .max)
        }
        // What a twin listing the Hermes first reads already: the one on
        // screen its profile in use (All's too, when on), a kept one each
        // of its profiles. A copy keeps the rest, so a profile only it
        // lists is still read (#2754 review).
        func readsAlready(_ other: UUID) -> [String] {
            guard other == activeDashboardID else { return otherCombinedDashboardProfiles(other) ?? ["default"] }
            return [activeProfile] + (isAllProfilesChatsOn ? allProfilesIncluded : [])
        }
        return savedDashboardRegistry.dashboards.compactMap { dashboard in
            guard dashboard.id != activeDashboardID, isInCombinedGroup(dashboard.id),
                  keptDashboardRuntimes[dashboard.id] != nil else { return nil }
            let covered = order.filter { listsItFirst($0, before: dashboard.id) }.flatMap(readsAlready)
            let profiles = (otherCombinedDashboardProfiles(dashboard.id) ?? ["default"])
                .filter { profile in !covered.contains { Self.profilesMatch($0, profile) } }
            // A copy of a Hermes another dashboard shows whole already.
            guard !profiles.isEmpty else { return nil }
            let name = dashboard.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return (dashboard.id, name, profiles)
        }
    }

    /// Whether the host's notifier plugin keeps saved artifacts (plugin
    /// 0.177+, issue 2467).
    var supportsArtifactPins: Bool {
        notifierPlugin.reports(ArtifactPinsClient.capability)
    }

    /// Whether the host's notifier plugin takes an artifact out of the lists
    /// and leaves its file alone.
    var supportsArtifactRemove: Bool {
        notifierPlugin.reports(ArtifactRemovalClient.removeCapability)
    }

    /// Whether the host's notifier plugin deletes an artifact's file, once
    /// it has said which file that is.
    var supportsArtifactDelete: Bool {
        notifierPlugin.reports(ArtifactRemovalClient.deleteCapability)
    }

    /// Removals and deletes on `dashboard`, the one on screen as they
    /// began: once another is, nothing more is sent, least of all there.
    func artifactRemovalClient(on dashboard: UUID?) -> ArtifactRemovalClient {
        ArtifactRemovalClient(request: { [weak self] path, body, readsOnly in
            guard let self, self.activeDashboardID == dashboard, let bridge = self.dashboardTicketBridge else {
                throw ArtifactRemovalClient.Failure.movedOn
            }
            let sending = ArtifactRequestSending()
            do {
                return try await bridge.requestJSON(
                    path: path, method: "POST", body: body, timeoutMilliseconds: 35_000, readsOnly: readsOnly,
                    beforeSend: { [weak self] in
                        guard self?.activeDashboardID == dashboard else { throw ArtifactRemovalClient.Failure.movedOn }
                        sending.began = true
                    }
                )
            } catch DashboardTicketBridgeError.signInRequired where sending.began {
                // Sign-in came up with the request out (`settleOnSignIn`), or
                // refused it: which one isn't told, and it may have worked.
                throw ArtifactRemovalClient.Failure.unanswered
            }
        })
    }

    /// Changes every Artifacts list the profile keeps on that dashboard, the
    /// one open or not, as its Hermes took a removal, an Undo or a delete:
    /// the page's, each chat's own, and Saved. One left as it was would open
    /// on a row that's gone, offline for good.
    func changeKeptArtifacts(_ change: ArtifactsClient.KeptChange, profile: String, on dashboardID: UUID?) async {
        guard let dashboardID, !change.hostIDs.isEmpty else { return }
        await changeKeptAnswers(dashboardID: dashboardID, profile: profile) { route, answer in
            ArtifactsClient.answer(answer, keptFor: route, after: change)
        }
    }

    /// The same for the other `profiles` whose kept lists have a deleted
    /// path. On this host it's the file just deleted; on a machine of the
    /// profile's own it isn't, so its host is asked, and one it still has
    /// stays as it is. `deleted`: by the profile each was deleted in.
    func changeArtifactsKeptElsewhere(deleted: [String: Set<String>], among profiles: Set<String>, on dashboardID: UUID?) async {
        guard let dashboardID else { return }
        let client = artifactRemovalClient(on: dashboardID)
        let paths = deleted.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        for profile in profiles {
            let others = paths.subtracting(deleted[profile] ?? [])
            guard !others.isEmpty else { continue }
            let found = ArtifactsFound()
            await offlineChatCache.changeAnswers(dashboardID: dashboardID, profile: profile) { route, answer in
                found.ids.formUnion(ArtifactsClient.kept(others, in: answer, for: route))
                return nil
            }
            // One still on its way has nothing kept to look in yet, and may
            // have been answered before the delete: all of them are asked
            // about then (issue 5521).
            if screenReadsOut.contains(where: {
                $0.dashboardID == dashboardID && $0.profile == profile && ArtifactsClient.isKeptList($0.route)
            }) { found.ids.formUnion(others) }
            // Only what its own lists have: its host needn't hear of the rest.
            guard !found.ids.isEmpty else { continue }
            let gone = await client.gone(found.ids.sorted(), profile: profile)
            await changeKeptArtifacts(.deleted(gone), profile: profile, on: dashboardID)
            // A list opened meanwhile may show what was kept before.
            if !gone.isEmpty { ArtifactsShownFeeds.forget(dashboard: dashboardID) }
        }
    }

    /// Whether the host's notifier plugin keeps project pinboards
    /// (capability `project-pins`, FEATURE_MAP "Project pinboard").
    var supportsProjectPins: Bool {
        notifierPlugin.reports(ProjectPinsClient.capability)
    }

    func projectPinsClient(beforeSend: @escaping @MainActor @Sendable () throws -> Void) -> ProjectPinsClient {
        ProjectPinsClient(request: { [weak self] path, method, body in
            guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            // A pinned file is sent whole, up to 25 MB. Recheck its owner
            // after any bridge readiness wait, before transmitting the body.
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "POST" ? 90_000 : 20_000,
                                                readsOnly: method == "GET", beforeSend: beforeSend)
        })
    }

    var artifactPinsClient: ArtifactPinsClient {
        ArtifactPinsClient(request: { [weak self] path, method, body in
            guard let bridge = self?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            // Saving a file copies it on the host, which takes a moment for
            // a large one.
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "POST" ? 90_000 : 20_000)
        })
    }

    /// Every id the open chat is known by, for its own Artifacts sheet, its
    /// checklists' ticks and its cards' taps. Empty when no chat with ids of
    /// its own is open (a room, a new chat). A Bot Chat has no row in the
    /// workspace's list: it goes by its own ids and the roster's registry id
    /// and lineage tip for it. Nor does a workstream's chat (left out of
    /// the list for its bot): it goes by its own ids, the durable one its
    /// bot's profile confirmed and the plugin's id for it (issue 2520).
    /// A far chat goes by its ids on its own dashboard, read in its scope.
    var activeChatArtifactSessionIDs: [String] {
        guard chatOnScreenIsInScope else { return onChatRuntimeValue(unreachable: []) { activeChatArtifactSessionIDs } }
        // Another dashboard's chat leaves the Cron rows out: they're the
        // screen's, and one under the far chat's id would add its stored
        // id to these addresses (as the title menu's lookup, #3169).
        let far = !actingOnRuntimeOnScreen
        if let session = far ? uncachedActiveChatSessionSummary(includingCronRuns: false) : activeChatSessionSummary {
            let seeds = [session.id, session.storedSessionId].compactMap { $0 } + session.alternateIds
            return Array(chatOwnSessionIDs(for: session.id, includingCronRuns: !far).union(seeds)).sorted()
        }
        guard activeRoomSurface == nil, offlineChatPresentation == nil, !showsPendingNewChat,
              let sessionID = activeSessionId, !sessionID.isEmpty else { return [] }
        guard let profile = botChatStoreProfile(forSessionID: sessionID) else {
            return activeWorkstreamChatIDs(sessionID)
        }
        // The open id is the runtime one; its store keeps the durable id,
        // confirmed under the bot's profile even when the registry hasn't
        // noted the chat yet (after a relaunch).
        var ids = chatOwnSessionIDs(for: sessionID, includingCronRuns: !far)
        if let durable = ChatScrollIdentityNormalization.sessionID(
            confirmedDurableSessionID(forRuntime: sessionID, profile: profile)
        ) {
            ids.insert(durable)
        }
        if let bot = botRoster.first(where: { Self.profilesMatch($0.name, profile) }) {
            ids.formUnion(Self.botChatIDs(bot))
        }
        return ids.sorted()
    }

    /// A workstream's chat by its ids, when it's open on its bot's profile,
    /// the store its checklists, taps and files are kept in; else none.
    private func activeWorkstreamChatIDs(_ sessionID: String) -> [String] {
        var ids = chatOwnSessionIDs(for: sessionID, includingCronRuns: actingOnRuntimeOnScreen).union([sessionID])
        guard let profile = botWork.workstreamProfile(forSession: ids),
              Self.profilesMatch(profile, activeProfile) else { return [] }
        if let durable = ChatScrollIdentityNormalization.sessionID(
            confirmedDurableSessionID(forRuntime: sessionID, profile: profile)
        ) {
            ids.insert(durable)
        }
        if let item = botWork.workstream(forSession: ids)?.item, !item.sessionID.isEmpty {
            ids.insert(item.sessionID)
        }
        return ids.sorted()
    }

    /// The stores an Artifacts list reads. A chat's own list reads the
    /// chat's store: a Bot Chat is kept in its bot's profile. The Artifacts
    /// page reads the profile in use (each profile All shows, while it's
    /// on) and every other bot's Bot Chat.
    func artifactSources(for scope: ArtifactScope) -> [ArtifactSource] {
        switch scope {
        case .chat(let ids, let far):
            // A far chat's store is its own dashboard's, read through its
            // kept connection (its Bot Chat opens through a switch).
            if let far, far.dashboardID != activeDashboardID {
                return [ArtifactSource(profile: far.profile, sessionIDs: ids, dashboardID: far.dashboardID)]
            }
            guard let bot = botStoreProfile(forSessionIDs: ids) else {
                return [ArtifactSource(profile: activeProfile, sessionIDs: ids)]
            }
            return [ArtifactSource(profile: bot, sessionIDs: ids, label: botLabel(bot), isBotChat: true)]
        case .bot(let name, let far):
            if let far, far != activeDashboardID {
                let bot = farBotRoster(in: far).first { Self.profilesMatch($0.name, name) }
                return [ArtifactSource(profile: name, sessionIDs: [],
                                       label: bot?.displayLabel ?? farBotName(name, on: far),
                                       botChatIDs: bot.map(Self.botChatIDs) ?? [],
                                       botLabel: bot?.displayLabel,
                                       dashboardID: far)]
            }
            // The bot's whole profile, as `.profile` reads the one in use.
            let bot = botRoster.first { Self.profilesMatch($0.name, name) }
            let inUse = Self.profilesMatch(name, activeProfile)
            return [ArtifactSource(profile: name, sessionIDs: [],
                                   label: inUse ? nil : (bot?.displayLabel ?? profileDisplayName(name)),
                                   botChatIDs: bot.map(Self.botChatIDs) ?? [], botLabel: bot?.displayLabel)]
        case .profile:
            // The profile in use is read even when All leaves it out.
            var listed = [activeProfile]
            if isAllProfilesChatsOn {
                listed += allProfilesIncluded.filter { !Self.profilesMatch($0, activeProfile) }
            }
            var sources = listed.map { profile in
                // A profile read whole that is also a bot's still names its
                // Bot Chat's rows after the bot.
                let bot = botRoster.first { Self.profilesMatch($0.name, profile) }
                return ArtifactSource(profile: profile, sessionIDs: [],
                                      label: Self.profilesMatch(profile, activeProfile) ? nil : profileDisplayName(profile),
                                      botChatIDs: bot.map(Self.botChatIDs) ?? [], botLabel: bot?.displayLabel)
            }
            // A bot whose whole profile is read already has its chat listed.
            for bot in botRoster where !listed.contains(where: { Self.profilesMatch($0, bot.name) }) {
                let ids = Self.botChatIDs(bot)
                guard !ids.isEmpty else { continue }
                sources.append(ArtifactSource(profile: bot.name, sessionIDs: ids, label: bot.displayLabel,
                                              isBotChat: true))
            }
            // The page reaches every combined dashboard (Eric, 2026-11-16),
            // with or without All: each profile of each other one, read
            // through its kept connection, its rows named by that dashboard
            // and profile, a chip per dashboard to narrow to one.
            for dashboard in otherCombinedArtifactDashboards {
                for profile in dashboard.profiles {
                    let label = profile == "default" ? dashboard.name : "\(dashboard.name) · \(profile)"
                    sources.append(ArtifactSource(profile: profile, sessionIDs: [], label: label,
                                                  dashboardID: dashboard.id))
                }
            }
            return sources
        }
    }

    /// The bot whose Bot Chat the open id is, by the store that keeps it or
    /// the roster's chat it was rebound to; nil for any other chat. Its ids
    /// and the store its ticks and taps go to both ask here, so they agree.
    func botChatStoreProfile(forSessionID sessionID: String) -> String? {
        botStoreProfile(forSessionIDs: [sessionID]) ?? reboundBotChatProfile(sessionID)
    }

    /// The bot whose Bot Chat a runtime id was rebound to (a shortcut
    /// reopening a dead runtime records only its durable id).
    private func reboundBotChatProfile(_ sessionID: String) -> String? {
        botRoster.first { bot in
            guard let durable = confirmedDurableSessionID(forRuntime: sessionID, profile: bot.name) else { return false }
            return Self.botChatIDs(bot).contains(durable)
        }?.name
    }

    /// A bot's Bot Chat by its registry id and lineage tip.
    private static func botChatIDs(_ bot: BotProfile) -> [String] {
        Set([bot.canonicalSession?.id, bot.canonicalSession?.resolvedID].compactMap { id -> String? in
            let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }).sorted()
    }

    private func botLabel(_ profile: String) -> String {
        botRoster.first(where: { $0.name == profile })?.displayLabel ?? profile
    }

    /// Whether the transcript on screen is the chat a reveal waits for.
    func isShowingChat(for reveal: ArtifactReveal) -> Bool {
        guard let opening = reveal.opening else { return true }
        guard let active = activeSessionId, !active.isEmpty else { return false }
        return active == opening || chatOwnSessionIDs(for: active).contains(opening)
    }

    /// Opens the artifact's chat (unless it's the open one) and scrolls to
    /// the message it came from.
    func showArtifactInChat(_ item: ArtifactItem, chatIsOpen: Bool) {
        // Another profile's chat doesn't open during a call (it says so),
        // so nothing waits to scroll.
        let refused = !chatIsOpen && item.otherProfile != nil && !item.isBotChat && isCallEndingProfileSwitch
        if !refused {
            pendingArtifactReveal = ArtifactReveal(messageID: item.messageID, opening: chatIsOpen ? nil : item.sessionID)
        }
        guard !chatIsOpen else { return }
        dismissSidebarDrawer(opening: true)
        if item.isBotChat {
            // A Bot Chat opens the way Bots opens it, under the bot's profile.
            openLinkedBotChat(item.otherProfile ?? activeProfile)
        } else if let profile = item.otherProfile {
            // Another profile's chat opens the way All opens it.
            openOtherProfileChat(item.sessionID, inProfile: profile)
        } else {
            requestOpenSession(item.sessionID)
        }
    }
}

/// Whether a request was handed over to be sent.
@MainActor
private final class ArtifactRequestSending {
    var began = false
}

/// What a look through the kept answers found; written on the
/// store's queue, read once the look is over.
private final class ArtifactsFound: @unchecked Sendable {
    var ids: Set<String> = []
}
