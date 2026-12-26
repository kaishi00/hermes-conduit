//
//  AppState+KeptChatCards.swift
//  Conduit
//
//  The cards of a chat kept beside the one on screen, or in a window of its
//  own (A chat beside the open one, Cards Hermes shows in
//  docs/FEATURE_MAP.md; intelligent UI stage 1c part 3): its cards' fields,
//  sends, taps and code act on that chat, through its own dashboard and
//  composer, as the open chat's do on it (Eric, 2026-12-23).
//

import Foundation

extension AppState {
    /// The kept chat's way to act from a card, as `richCardActionContext`
    /// is the open chat's: a send goes into that chat as its composer's
    /// would, a tap to its dashboard's plugin with its ids, and a card's
    /// state is kept on its dashboard. Nil when the chat has no id to name
    /// or its dashboard isn't connected here.
    func richCardActionContext(keptChat chat: BackgroundChat) -> RichCardActionContext? {
        guard isKeptChat(chat), keptChatRuntime(for: chat) != nil else { return nil }
        let sessionIDs = keptChatCardSessions(chat)
        guard !sessionIDs.isEmpty,
              let chatKey = RichCardActionContext.chat(dashboard: "\(chat.dashboardID)", profile: chat.profile,
                                                       // The card's own key here, never sent: it stays
                                                       // put through a rebind so typed fields and a
                                                       // tap's hold keep (#5266's review).
                                                       sessionID: chat.durableSessionID ?? sessionIDs.first) else { return nil }
        let profile = keptChatConversationProfile(chat)
        let reports = keptChatCardReports(chat)
        let reportsTaps = reports.contains(RichCardActionContext.capability)
        let reportsDrops = reports.contains(RichCardActionContext.dropCapability)
        let reportsState = reports.contains(RichCardStateAccess.capability)
        let composer = chat.state.predictive
        let tap: (@MainActor ([String: Any], String) async throws -> Void)?
        if reportsTaps {
            tap = { [weak self] body, message in
                guard let self, let bridge = self.keptChatCardBridge(chat) else { throw DashboardTicketBridgeError.notReady }
                let ids = self.keptChatCardSessions(chat)
                guard !ids.isEmpty else { throw DashboardTicketBridgeError.notReady }
                var body = body
                body["sessions"] = Array(ids.prefix(4))
                let answer: [String: Any] = try await bridge.requestJSON(
                    path: RichCardActionContext.tapPath(profile: profile), method: "POST", body: body)
                // The message goes into that chat while its own composer is
                // empty, as on the open chat; otherwise the host forgets the tap.
                // A turn that started while the tap was on its way would
                // take the words as a steer, so it waits for the chat to rest.
                guard self.canSendInKeptChat(chat), composer.isEmpty, !chat.isRunning,
                      await self.sendInKeptChat(chat, text: message, returnsWordsIfItsPaneWent: false) else {
                    if let id = answer["id"] as? String, reportsDrops {
                        let _: [String: Any]? = try? await bridge.requestJSON(
                            path: RichCardActionContext.dropPath(profile: profile, id: id), method: "DELETE")
                    }
                    throw DashboardTicketBridgeError.notReady
                }
            }
        } else {
            tap = nil
        }
        var context = RichCardActionContext(
            sessionIDs: sessionIDs, chat: chatKey,
            canSend: canSendInKeptChat(chat) && !chat.isRunning,
            composer: composer,
            send: { [weak self] text in
                Task { @MainActor in
                    guard let self else { return }
                    // As its own send, a send clears the last notice; one
                    // that doesn't go says so, and the button stays to tap again.
                    chat.state.composerNotice = nil
                    guard !(await self.sendInKeptChat(chat, text: text, returnsWordsIfItsPaneWent: false)) else { return }
                    chat.state.composerNotice = AppLocalization.string(
                        "Couldn't send here. Try again, or open the chat to send from there.", table: .chat)
                }
            },
            tap: tap)
        context.storeProfile = profile
        if reports.contains(ReplyCardAccess.capability) {
            context.replyCards = .through(profile: profile) { [weak self] in self?.keptChatCardBridge(chat) }
        }
        if reports.contains(PagesClient.cardsCapability) {
            context.keeping = CardKeeping(client: .through(profile: profile, exports: reports.contains(CardExportAccess.capability)) { [weak self] in
                self?.keptChatCardBridge(chat)
            }, sessionIDs: sessionIDs)
        }
        if reports.contains(CardExportAccess.capability) {
            context.exports = .through(PagesClient.through(profile: profile) { [weak self] in self?.keptChatCardBridge(chat) })
        }
        if reportsState {
            let savePath = RichCardStateAccess.savePath(profile: profile)
            // A running card keeps this access, so each read and save asks
            // again which ids are still this chat's (#5265's review).
            context.cardState = RichCardStateAccess(
                read: { [weak self] in
                    guard let self, let bridge = self.keptChatCardBridge(chat) else { return nil }
                    let ids = self.keptChatCardSessions(chat)
                    guard !ids.isEmpty else { return nil }
                    let readPath = RichCardStateAccess.readPath(profile: profile, sessionIDs: ids)
                    let answer: [String: Any]? = try? await bridge.requestJSON(path: readPath, timeoutMilliseconds: 5000)
                    return answer?["states"] as? [String: Any]
                },
                save: { [weak self] body in
                    // A pane closing ends its cards, and their last save goes
                    // after the keep is gone: it still goes to its dashboard.
                    guard let self, let bridge = self.keptChatCardSaveBridge(chat) else { return false }
                    let ids = self.keptChatCardSessions(chat)
                    guard !ids.isEmpty else { return false }
                    var body = body
                    body["sessions"] = Array(ids.prefix(4))
                    let answer: [String: Any]? = try? await bridge.requestJSON(path: savePath, method: "POST", body: body)
                    return answer != nil
                })
        }
        return context
    }

    /// The kept chat's checklists, ticked on its own dashboard with its ids,
    /// as `richChecklistContext` is the open chat's.
    func richChecklistContext(keptChat chat: BackgroundChat) -> RichChecklistContext? {
        guard keptChatCardReports(chat).contains(RichChecklistContext.capability) else { return nil }
        let sessionIDs = keptChatCardSessions(chat)
        guard !sessionIDs.isEmpty else { return nil }
        let profile = keptChatConversationProfile(chat)
        let scope = RichChecklistContext.scope(
            profile: RichChecklistContext.keyProfile(profile, dashboard: chat.dashboardID),
            sessionIDs: sessionIDs)
        return RichChecklistContext(
            scope: scope,
            sessionIDs: sessionIDs,
            // As the card's own reads and saves, each asks again which ids
            // are still this chat's.
            read: { [weak self] in
                guard let self, let bridge = self.keptChatCardBridge(chat) else { throw DashboardTicketBridgeError.notReady }
                let ids = self.keptChatCardSessions(chat)
                guard !ids.isEmpty else { throw DashboardTicketBridgeError.notReady }
                return RichChecklistContext.ticks(try await bridge.requestJSON(
                    path: RichChecklistContext.readPath(profile: profile, sessionIDs: ids)))
            },
            save: { [weak self] body in
                guard let self, let bridge = self.keptChatCardBridge(chat) else { throw DashboardTicketBridgeError.notReady }
                let ids = self.keptChatCardSessions(chat)
                guard !ids.isEmpty else { throw DashboardTicketBridgeError.notReady }
                var body = body
                body["sessions"] = Array(ids.prefix(4))
                return RichChecklistContext.ticks(try await bridge.requestJSON(
                    path: RichChecklistContext.savePath(profile: profile), method: "POST", body: body))
            })
    }

    /// What the kept chat's dashboard's plugin takes for its cards, of
    /// taps, dropped taps, card state, checklists, kept cards and exports; none once it isn't
    /// kept or connected.
    func keptChatCardReports(_ chat: BackgroundChat) -> [String] {
        guard isKeptChat(chat), let runtime = keptChatRuntime(for: chat),
              // The dashboard on screen keeps its reports through a drop.
              chat.dashboardID != dashboardIDOnScreen || runtimeOnScreen.isConnected else { return [] }
        let all = [RichCardActionContext.capability, RichCardActionContext.dropCapability,
                   RichCardStateAccess.capability, ReplyCardAccess.capability, RichChecklistContext.capability,
                   PagesClient.cardsCapability, CardExportAccess.capability]
        return act(onRuntime: runtime) { all.filter { notifierPlugin.reports($0) } }
    }

    /// Which rows of a kept workstream's chat the bot wrote, as its host
    /// proved them; empty for any other chat.
    func keptChatCoordinatorRows(_ chat: BackgroundChat) -> [Int: WorkstreamBrief.Receipt] {
        readingKeptChatRuntime(chat) {
            botWork.workstream(forSession: Set(Self.keptChatCardSessionIDs(chat)), of: chat.profile)?.item.coordinatorRows ?? [:]
        }
    }

    /// The ids a kept chat's cards name to the host: every id it was known
    /// by, its stored one included.
    nonisolated static func keptChatCardSessionIDs(_ chat: BackgroundChat) -> [String] {
        Array(Set(chat.sessionIDs + [chat.durableSessionID].compactMap { $0 }).filter { !$0.isEmpty }).sorted()
    }

    /// Those ids less any Hermes has since bound to another chat, as its
    /// sends leave them out (`keptChatSendTarget`), so a card never names
    /// another chat's turn or store.
    func keptChatCardSessions(_ chat: BackgroundChat) -> [String] {
        readingKeptChatRuntime(chat) {
            let index = conversationIdentityIndex
            return Self.keptChatCardSessionIDs(chat).filter { id in
                guard let durable = index.durableID(forRuntime: id, profile: chat.profile) else { return true }
                return chat.sessionIDs.contains(durable) || chat.durableSessionID == durable
            }
        }
    }

    /// The kept chat's own dashboard's plugin bridge: the screen's for a
    /// chat on the dashboard on screen, else its kept connection's. Nil once
    /// the chat is kept no longer or its dashboard isn't connected.
    func keptChatCardBridge(_ chat: BackgroundChat) -> DashboardTicketBridge? {
        guard isKeptChat(chat), let runtime = keptChatRuntime(for: chat) else { return nil }
        return act(onRuntime: runtime) { dashboardTicketBridge }
    }

    /// Where the kept chat's files are read: its own dashboard, as the
    /// profile it runs in, which `hostPaths(ofSentFile:keptChat:)` looks
    /// them up as too. With that dashboard's connection gone, a reader that
    /// finds no file, never the dashboard on screen's.
    func keptChatMediaResolver(_ chat: BackgroundChat) -> GatewayMediaDataURLResolver {
        let profile = keptChatRunsIn(chat)
        guard chat.dashboardID == dashboardIDOnScreen || keptDashboardRuntimes[chat.dashboardID] != nil else {
            return keptGatewayMediaResolver(dashboardID: chat.dashboardID, profile: profile)
        }
        return readingKeptChatRuntime(chat) { gatewayMediaResolver(for: profile) }
    }

    /// `hostPaths(ofSentFile:)` for a file sent in the kept chat: looked up
    /// with its own ids on its own dashboard. Its working folder isn't known
    /// here, so what the plugin doesn't find is looked for in the home
    /// folder, never in the folder of the chat on screen.
    func hostPaths(ofSentFile path: String, keptChat chat: BackgroundChat) async -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.isAbsoluteWorkspacePath(trimmed) else { return [trimmed] }
        let ids = keptChatCardSessions(chat)
        if !ids.isEmpty, let runtime = keptChatRuntime(for: chat),
           act(onRuntime: runtime, { notifierPlugin.reports(WorkspaceFilesClient.resolveCapability) }),
           let bridge = keptChatCardBridge(chat) {
            let files = WorkspaceFilesClient(profile: keptChatRunsIn(chat), request: { path, method, body in
                try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 45_000)
            })
            if let found = try? await files.resolve(path: trimmed, sessionIDs: ids) { return [found] }
        }
        return Self.sentFileCandidates(trimmed, inFolder: trimmed)
    }

    /// Where a kept chat's cards save, kept or not: its dashboard while it's
    /// connected, so the save its cards make as its pane closes still lands.
    func keptChatCardSaveBridge(_ chat: BackgroundChat) -> DashboardTicketBridge? {
        let runtime: DashboardRuntime
        if chat.dashboardID == dashboardIDOnScreen {
            runtime = runtimeOnScreen
        } else {
            guard let kept = keptDashboardRuntimes[chat.dashboardID], kept.client.isConnected else { return nil }
            runtime = kept.runtime
        }
        return act(onRuntime: runtime) { dashboardTicketBridge }
    }
}
