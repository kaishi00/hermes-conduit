import Foundation
import OSLog

private let botWorkLogger = Logger(subsystem: "com.milim.relay", category: "BotWork")

/// A Bot Chat hold released while its dashboard was going away: retried when
/// that dashboard connects again (#5060's leftovers).
struct PendingVoiceCallLeft: Equatable {
    let dashboard: UUID
    /// The dashboard's normalized host when the release was queued: a saved
    /// dashboard moved to another server doesn't get this server's call
    /// metadata (#5060's leftovers).
    let origin: String
    let profile: String
    let chat: String
    let call: String?
    let at: Date
}

/// Each bot's work as Conduit last read it, by bot profile, for the Bot
/// Chat's Work strip and panel and a workstream's bar. It opens on the
/// answer kept on the phone and asks the plugin again (#1533).
@MainActor
final class BotWorkStore: ObservableObject {
    @Published private(set) var snapshots: [String: BotWorkSnapshot] = [:] {
        didSet {
            onWorkChanged?()
            let ids = snapshots.values.reduce(into: Set<String>()) { $0.formUnion($1.sessionIDs) }
            guard ids != workstreamSessionIDs else { return }
            workstreamSessionIDs = ids
            workstreamsGeneration &+= 1
            onWorkstreamsChanged?()
        }
    }
    /// Called when the set of workstream chats changes, so lists already
    /// shown (All profiles, search, the Chats list) leave out one that just became known.
    var onWorkstreamsChanged: (@MainActor () -> Void)?
    /// Called when any bot's work changes, for a search that names it.
    var onWorkChanged: (@MainActor () -> Void)?
    /// What the last action on each bot's work said when it did nothing
    /// ("W3 can't continue while it's running"), for its panel to show.
    /// The last refusal per bot, with the workstream it was for.
    struct Refusal {
        let ref: String?
        let text: String
        /// Which press it answered: the panel and a workstream's bar both
        /// show it, and VoiceOver says it once.
        let id = UUID()
        var key: String { "refusal|\(id.uuidString)" }
    }
    @Published private(set) var refusals: [String: Refusal] = [:] {
        didSet {
            for (profile, was) in oldValue where refusals[profile]?.id != was.id { onRefusalGone?(was.key) }
        }
    }
    /// Called with the key of a refusal that went (`refusalKey`), whoever
    /// cleared it: a server switch, a call or Needs you can, with no panel
    /// or bar on screen to see it go.
    var onRefusalGone: (@MainActor (String) -> Void)?
    /// Each bot's Resolved list as far as it was read, while its panel
    /// shows it.
    @Published private(set) var resolvedLists: [String: ResolvedList] = [:]
    /// Bots whose work couldn't be read and has nothing kept to show, so
    /// their panel says so rather than waiting for good.
    @Published private(set) var unread: Set<String> = []
    /// Actions on their way, by bot and ref, so a button isn't tapped twice.
    @Published private(set) var acting: Set<String> = []
    /// Every workstream's chat Conduit knows of, on every bot, worked out
    /// once per list rather than for each chat row.
    private(set) var workstreamSessionIDs: Set<String> = []
    /// Bumped when `workstreamSessionIDs` changes, for the lists kept by it.
    private(set) var workstreamsGeneration = 0
    /// Bots whose list is being read, so two views showing it share one read.
    private var reading: Set<String> = []
    /// When a call's request last read a bot's work before deciding it isn't
    /// a workstream's: again only after a minute while it still hasn't
    /// loaded, so a host whose list won't load doesn't hold every request up
    /// and one failed read isn't the last.
    var callPreReads: [String: Date] = [:]
    static let callPreReadRetry: TimeInterval = 60
    private var rereads: Set<String> = []
    /// Bumped by a server change (every bot) and by an action (its bot), so
    /// a list read before either never lands over what came after it.
    private var epoch = 0
    private var actions: [String: Int] = [:]

    struct ResolvedList: Equatable {
        var items: [BotWorkItem] = []
        var more = false
        var isLoading = false
        var failed = false
    }

    func resolvedList(_ profile: String) -> ResolvedList? { resolvedLists[profile] }

    func setResolvedList(_ list: ResolvedList?, profile: String) {
        guard resolvedLists[profile] != list else { return }
        resolvedLists[profile] = list
    }

    /// A row the user resolved joins the top of the Resolved list, one
    /// started for it if none was read, so its chat, if open, still knows
    /// it (the rest pages in after it); one reopened leaves it.
    func fileResolved(_ item: BotWorkItem, profile: String) {
        guard var list = resolvedLists[profile] else {
            if item.isClosed { resolvedLists[profile] = ResolvedList(items: [item], more: true) }
            return
        }
        list.items.removeAll { $0.ref == item.ref }
        if item.isClosed { list.items.insert(item, at: 0) }
        resolvedLists[profile] = list
    }

    struct ReadMark: Equatable {
        let epoch: Int
        let actions: Int
    }

    func mark(_ profile: String) -> ReadMark { ReadMark(epoch: epoch, actions: actions[profile, default: 0]) }
    func isCurrent(_ mark: ReadMark, profile: String) -> Bool { mark == self.mark(profile) }
    func noteAction(_ profile: String) {
        actions[profile, default: 0] += 1
        forgetFree(profile)
    }

    /// The bot's free places aren't known until its work is read again.
    private func forgetFree(_ profile: String) {
        if snapshots[profile]?.capacity != nil { snapshots[profile]?.forgetFree() }
    }

    /// Saves on their way that change how many are free, by bot: a list read
    /// meanwhile may still count by the old limit, so it doesn't say.
    private var limitSaves: [String: Int] = [:]
    func beginLimitSave(_ profile: String) {
        limitSaves[profile, default: 0] += 1
        noteAction(profile)
    }
    func endLimitSave(_ profile: String) { limitSaves[profile] = max(0, limitSaves[profile, default: 0] - 1) }

    /// How many lists Hermes has answered for the bot: one asked since a
    /// count was taken is newer than it, where a read that failed keeps the
    /// last list up.
    private(set) var listsRead: [String: Int] = [:]
    func noteListRead(_ profile: String) { listsRead[profile, default: 0] += 1 }

    func snapshot(_ profile: String) -> BotWorkSnapshot? { snapshots[profile] }

    func set(_ snapshot: BotWorkSnapshot) {
        var snapshot = snapshot
        if limitSaves[snapshot.profile, default: 0] > 0 { snapshot.forgetFree() }
        if unread.contains(snapshot.profile) { unread.remove(snapshot.profile) }
        guard snapshots[snapshot.profile] != snapshot else { return }
        snapshots[snapshot.profile] = snapshot
    }

    /// A read that got nothing: said only while there's no list to show. The
    /// list kept up stops saying how many are free.
    func noteUnread(_ profile: String) {
        forgetFree(profile)
        guard snapshots[profile] == nil, !unread.contains(profile) else { return }
        unread.insert(profile)
    }

    /// Whether the bot's work couldn't be read and nothing is kept of it.
    func couldNotRead(_ profile: String) -> Bool { snapshots[profile] == nil && unread.contains(profile) }

    /// A new try: the panel waits again rather than saying it failed.
    func retryReading(_ profile: String) {
        if unread.contains(profile) { unread.remove(profile) }
    }

    /// A row as an action left it; `reopened` puts one back from the
    /// Resolved list.
    func replace(_ item: BotWorkItem, profile: String, reopened: Bool = false) {
        guard let snapshot = snapshots[profile] else { return }
        snapshots[profile] = reopened ? snapshot.reopening(item) : snapshot.replacing(item)
    }

    /// A question as the user's tap answered it.
    func answer(_ id: String, approved: Bool, profile: String) {
        answer(id, with: approved ? .approve : .decline, profile: profile)
    }

    func answer(_ id: String, with given: BotQuestionAnswer, profile: String) {
        guard let snapshot = snapshots[profile] else { return }
        snapshots[profile] = snapshot.answering(id, with: given)
    }

    func clear() {
        snapshots = [:]
        resolvedLists = [:]
        refusals = [:]
        unread = []
        acting = []
        reading = []
        rereads = []
        limitSaves = [:]
        callPreReads = [:]  // another server's bots: read again there
        epoch += 1
    }

    /// The dashboard's connection was let go: no panel or bar can clear them.
    func clearRefusals() {
        if !refusals.isEmpty { refusals = [:] }
    }

    /// A bot's refusal for the panel; with `ref`, only one for that
    /// workstream, so a late refusal for W1 never shows on W2's bar.
    func refusal(_ profile: String, ref: String? = nil) -> String? {
        guard let refusal = refusals[profile] else { return nil }
        if let ref, refusal.ref != ref { return nil }
        return refusal.text
    }

    /// The refusal a bot's panel or bar shows, for `announcesError`; the
    /// same for every one that shows none.
    func refusalKey(_ profile: String, ref: String? = nil) -> String {
        guard refusal(profile, ref: ref) != nil, let shown = refusals[profile] else { return "refusal" }
        return shown.key
    }

    func setRefusal(_ text: String?, profile: String, ref: String? = nil) {
        let shown = refusals[profile]
        guard shown?.text != text || (text != nil && shown?.ref != ref) else { return }
        refusals[profile] = text.map { Refusal(ref: ref, text: $0) }
    }

    static func actingKey(profile: String, ref: String) -> String { "\(profile)\u{1F}\(ref)" }

    func isActing(_ ref: String, profile: String) -> Bool {
        acting.contains(Self.actingKey(profile: profile, ref: ref))
    }

    func begin(_ ref: String, profile: String) -> Bool {
        acting.insert(Self.actingKey(profile: profile, ref: ref)).inserted
    }

    func end(_ ref: String, profile: String) {
        acting.remove(Self.actingKey(profile: profile, ref: ref))
    }

    func beginReading(_ profile: String) -> Bool { reading.insert(profile).inserted }
    func isReading(_ profile: String) -> Bool { reading.contains(profile) }
    func endReading(_ profile: String) { reading.remove(profile) }
    /// An action asked for a read while one was on its way, which its mark
    /// will drop: the read under way goes again when it's done.
    func readAgain(_ profile: String) { rereads.insert(profile) }
    func takeReadAgain(_ profile: String) -> Bool { rereads.remove(profile) != nil }

    /// Whether a chat row is one of a bot's workstreams, by any of its ids.
    func isWorkstream(_ session: SessionSummary) -> Bool {
        Self.isWorkstream(session, among: workstreamSessionIDs)
    }

    /// The same rule over a list of workstream ids.
    nonisolated static func isWorkstream(
        _ session: SessionSummary,
        among workstreamSessionIDs: Set<String>
    ) -> Bool {
        guard !workstreamSessionIDs.isEmpty else { return false }
        return !workstreamSessionIDs.isDisjoint(with: SessionContentSearch.identities(of: session))
    }

    /// The workstream a chat is, with its bot's profile. Of `owner`'s only,
    /// for a chat whose profile is known: two can hold the same chat id.
    func workstream(forSession ids: Set<String>, of owner: String? = nil) -> (profile: String, item: BotWorkItem)? {
        guard !ids.isEmpty else { return nil }
        for (profile, snapshot) in snapshots where Self.isOwner(owner, profile) {
            if let item = snapshot.item(forSession: ids) { return (profile, item) }
        }
        // A resolved one, opened from the Resolved list.
        for (profile, list) in resolvedLists where Self.isOwner(owner, profile) {
            if let item = list.items.first(where: { $0.kind == .workstream && $0.fromCall.isEmpty && ids.contains($0.sessionID) }) {
                return (profile, item)
            }
        }
        return nil
    }

    /// The bot whose workstream a chat is, also for one known only by the
    /// plugin's list of every workstream's chat (a resolved one whose
    /// Resolved list wasn't read). Nil for any other chat.
    func workstreamProfile(forSession ids: Set<String>, of owner: String? = nil) -> String? {
        guard !ids.isEmpty else { return nil }
        if let found = workstream(forSession: ids, of: owner) { return found.profile }
        return snapshots.keys.sorted().first { profile in
            Self.isOwner(owner, profile) && snapshots[profile].map { !$0.sessionIDs.isDisjoint(with: ids) } ?? false
        }
    }

    private static func isOwner(_ owner: String?, _ profile: String) -> Bool {
        owner.map { AppState.profilesMatch($0, profile) } ?? true
    }
}


extension AppState {
    /// Whether the host's plugin serves the Work panel's routes.
    var servesBotWorkstreams: Bool { notifierPlugin.reports(BotWorkstreamsClient.capability) }

    /// The dashboard in scope's: its requests go to that runtime's bridge as
    /// it is when each is sent (a reconnect's new one), whichever dashboard
    /// shows by then.
    func botWorkClient(profile: String) -> BotWorkstreamsClient {
        let runtime = shownRuntime
        return BotWorkstreamsClient(
            profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter,
            request: { [weak runtime] path, method, body in
                guard let bridge = runtime?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 30_000)
            }
        )
    }

    /// `botWorkClient` on the call's own dashboard: its plugin's parameter,
    /// and its bridge, held for the client's requests, so they reach that
    /// dashboard whichever shows by then.
    func callBotWorkClient(profile: String) -> BotWorkstreamsClient {
        let bridge = callBridge
        return BotWorkstreamsClient(
            profile: profile,
            parameter: onCallRuntime { notifierPlugin.dashboardProfileParameter },
            request: { path, method, body in
                guard let bridge else { throw DashboardTicketBridgeError.notReady }
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 30_000)
            }
        )
    }

    /// `id` while its dashboard is connected here (on screen or kept), nil
    /// once it isn't: what a call's request made for it checks it's still
    /// for.
    func liveDashboard(_ id: UUID?) -> UUID? {
        guard let id else { return activeDashboardID }
        return runtime(for: id) == nil ? nil : id
    }

    /// A voice call's job kept in its bot's registry (M5), so the Work
    /// panel lists it as a call's. Best effort, off the job's path: a
    /// plugin without the route, or a bot whose work is off, keeps none.
    func keepVoiceJobInRegistry(profile: String?, sessionID: String, title: String, instructions: String,
                                fromWatch: Bool, callChat: String? = nil, endedWith: String? = nil,
                                call: String? = nil) {
        // The call's own dashboard's plugin and registry, which another
        // combined dashboard may cover meanwhile (no-switch stage 2).
        guard let via = Self.voiceJobAdoptVia(plugin: onCallRuntime { notifierPlugin }, sessionID: sessionID, fromWatch: fromWatch)
        else { return }
        let bot = profile ?? voiceCallProfile
        let client = callBotWorkClient(profile: bot)
        let dashboard = voiceCallDashboardID
        Task { @MainActor [weak self] in
            var kept = false
            _ = await AppState.adoptOnce(
                stillCurrent: { AppState.sameDashboard(madeOn: dashboard, now: self?.liveDashboard(dashboard), appAlive: self != nil) },
                send: { _ = try await client.adopt(sessionID: sessionID, title: title, via: via, goal: instructions,
                                                   chat: callChat, result: endedWith, call: call)
                        kept = true },
                wait: { try? await Task.sleep(for: .seconds(3)) },
                failed: { attempt, error in
                    botWorkLogger.notice("Keeping a voice job in its bot's work registry failed (try \(attempt, privacy: .public)): \(String(describing: type(of: error)), privacy: .public) \(String(describing: error))")
                }
            )
            // The Work panel shows it now rather than at its next read, when
            // it's the dashboard on screen's.
            if kept, self?.activeDashboardID == dashboard { await self?.refreshBotWork(profile: bot) }
        }
    }

    /// A call that kept a job with `chat` ended: the bot's plugin sends what
    /// its Bot Chat's call held (Classic never saves its turns with the
    /// chat, so this is its only end). Best effort, on the dashboard in use;
    /// a send that can't land while its bridge is torn down (sign-out) waits
    /// for that dashboard to connect again.
    func voiceCallLeftChat(profile: String?, chat: String, call: String? = nil) {
        guard onCallRuntime({ notifierPlugin.reports(BotWorkstreamsClient.callEndedCapability) }), !chat.isEmpty else { return }
        let target = profile ?? voiceCallProfile
        guard let dashboard = voiceCallDashboardID, let origin = voiceCallLeftOrigin(for: dashboard) else {
            botWorkLogger.notice("Dropping a call-ended release for a Bot Chat with no connected dashboard to send it to")
            return
        }
        let pending = PendingVoiceCallLeft(dashboard: dashboard, origin: origin, profile: target,
                                           chat: chat, call: call, at: Date())
        if !pendingVoiceCallLefts.contains(where: {
            $0.dashboard == pending.dashboard && $0.origin == pending.origin && $0.profile == pending.profile
                && $0.chat == pending.chat && $0.call == pending.call
        }) {
            pendingVoiceCallLefts.append(pending)
        }
        flushPendingVoiceCallLefts(for: dashboard)
    }

    /// The bridge a release for `dashboard` goes over: the dashboard on
    /// screen's, a kept combined dashboard's, or the call's off-screen one.
    private func voiceCallLeftBridge(for dashboard: UUID) -> DashboardTicketBridge? {
        if dashboard == activeDashboardID { return dashboardTicketBridge }
        if let kept = keptDashboardRuntimes[dashboard] { return kept.bridge }
        if dashboard == callDashboardOffScreen { return callRuntimeOffScreen?.dashboardTicketBridge }
        return nil
    }

    /// The plugin status that knows `dashboard`'s capabilities.
    private func voiceCallLeftPlugin(for dashboard: UUID) -> NotifierPluginStatus? {
        if dashboard == activeDashboardID { return notifierPlugin }
        if let kept = keptDashboardRuntimes[dashboard] { return kept.runtime.notifierPlugin }
        if dashboard == callDashboardOffScreen { return callRuntimeOffScreen?.notifierPlugin }
        return nil
    }

    /// `dashboard`'s normalized host now, or nil when it isn't connected.
    private func voiceCallLeftOrigin(for dashboard: UUID) -> String? {
        let baseURL: String?
        if dashboard == activeDashboardID {
            baseURL = connection?.baseUrl
        } else if let kept = keptDashboardRuntimes[dashboard] {
            baseURL = kept.connection.baseUrl
        } else if dashboard == callDashboardOffScreen {
            baseURL = callRuntimeOffScreen?.connection?.baseUrl
        } else {
            baseURL = nil
        }
        if let baseURL, let normalized = try? ConnectionURLPolicy.normalizedBaseURL(baseURL) {
            return normalized
        }
        return savedDashboardRegistry.dashboard(with: dashboard)?.normalizedURL
    }

    /// Sends the call-ended releases waiting for `dashboard` only.
    /// Each entry is taken off the
    /// queue before its send, and put back for the next try if it doesn't
    /// land. Entries whose dashboard moved to another host or outlived the
    /// plugin's two-hour hold are dropped.
    func flushPendingVoiceCallLefts(for dashboard: UUID) {
        let now = Date()
        pendingVoiceCallLefts.removeAll { entry in
            if now.timeIntervalSince(entry.at) > 2 * 60 * 60 { return true }
            // Only an entry whose own dashboard moved to another host is
            // dropped; other dashboards' queued releases stay.
            guard let current = voiceCallLeftOrigin(for: entry.dashboard) else { return false }
            return entry.origin != current
        }
        guard voiceCallLeftOrigin(for: dashboard) != nil,
              let bridge = voiceCallLeftBridge(for: dashboard),
              let plugin = voiceCallLeftPlugin(for: dashboard),
              plugin.reports(BotWorkstreamsClient.callEndedCapability) else { return }
        let waiting = pendingVoiceCallLefts.filter { $0.dashboard == dashboard }
        guard !waiting.isEmpty else { return }
        pendingVoiceCallLefts.removeAll { $0.dashboard == dashboard }
        let parameter = plugin.dashboardProfileParameter
        for item in waiting {
            let client = BotWorkstreamsClient(
                profile: item.profile,
                parameter: parameter,
                request: { path, method, body in
                    try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 30_000)
                }
            )
            voiceCallLeftsSending += 1
            Task { @MainActor [weak self] in
                defer { self?.voiceCallLeftsSending -= 1 }
                var landed = false
                _ = await AppState.adoptOnce(
                    stillCurrent: { AppState.sameDashboard(madeOn: item.dashboard, now: self?.liveDashboard(item.dashboard), appAlive: self != nil) },
                    send: { try await client.callEnded(chat: item.chat, call: item.call); landed = true },
                    wait: { try? await Task.sleep(for: .seconds(3)) },
                    failed: { attempt, error in
                        botWorkLogger.notice("Telling the bot's work a call ended failed (try \(attempt, privacy: .public)): \(String(describing: type(of: error)), privacy: .public)")
                    }
                )
                guard let self, !landed else { return }
                if !self.pendingVoiceCallLefts.contains(where: {
                    $0.dashboard == item.dashboard && $0.origin == item.origin && $0.profile == item.profile
                        && $0.chat == item.chat && $0.call == item.call
                }) {
                    self.pendingVoiceCallLefts.append(item)
                }
                // The dashboard reconnected while this send was failing: try
                // it once on the replacement bridge, never in a loop on the
                // same one.
                if self.voiceCallLeftBridge(for: item.dashboard) !== bridge,
                   self.liveDashboard(item.dashboard) == item.dashboard {
                    self.flushPendingVoiceCallLefts(for: item.dashboard)
                }
            }
        }
    }

    /// A request from a call kept with one of a bot's workstreams' chats
    /// (Eric 2026-11-02): it goes into the workstream's own session through
    /// its bot's plugin, which takes it as the answer to a question the
    /// workstream waits on, as words that wait behind an approval it waits
    /// on, as an interrupt while it works, and as its next turn otherwise;
    /// no job session is made. What it did with the request (what to tell
    /// the call is for the live model, not localized), or nil when the
    /// chat isn't a workstream's.
    func sendCallRequestToWorkstream(_ thread: VoiceThreadTarget, _ request: String) async -> VoiceWorkstreamSend? {
        // The work read here is the dashboard on screen's: a call off its
        // own dashboard sends its request as a job there instead.
        guard callDashboardOffScreen == nil else { return nil }
        let ids = Set([thread.runtimeSessionID, thread.storedSessionID ?? ""].filter { !$0.isEmpty })
        let bot = thread.profile ?? voiceCallProfile
        if botWork.workstream(forSession: ids) == nil, botWork.snapshot(bot) == nil,
           botWork.callPreReads[bot].map({ Date().timeIntervalSince($0) >= BotWorkStore.callPreReadRetry }) ?? true {
            botWork.callPreReads[bot] = Date()
            // Its bot's work isn't read yet (just after a launch): read it
            // before the request becomes a job of its own.
            await refreshBotWork(profile: bot)
        }
        // A read already under way (the launch's own): its answer, not a
        // job, decides, for up to five seconds.
        var waited = 0
        while !Task.isCancelled, botWork.workstream(forSession: ids) == nil, botWork.snapshot(bot) == nil,
              botWork.isReading(bot), waited < 50 {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return nil
            }
            waited += 1
        }
        guard !Task.isCancelled else { return nil }
        guard let (profile, item) = botWork.workstream(forSession: ids) else {
            // A workstream's chat whose row isn't loaded (an older resolved
            // one): still no job of its own.
            guard botWork.workstreamSessionIDs.isDisjoint(with: ids) else {
                return VoiceWorkstreamSend(message: "This workstream isn't loaded right now, so that wasn't passed on. Say so, and suggest opening it from the Work panel.", passedOn: false)
            }
            return nil
        }
        let (words, leftContext, leftLines) = Self.workstreamWords(request, status: item.status)
        guard !words.isEmpty else { return VoiceWorkstreamSend(message: "There were no words to pass on.", passedOn: false) }
        // Another action on it is on its way (a Stop or Reply from the Work
        // panel): nothing was sent, so a retry can't send it twice.
        guard !botWork.isActing(item.ref, profile: profile) else {
            return VoiceWorkstreamSend(message: "This workstream is busy with another action, so that wasn't passed on yet. Say so, and offer to try again in a moment.", passedOn: false)
        }
        // Read before the send waits: a picture added or removed meanwhile
        // wasn't what this request left behind.
        let leftPicture = pendingScreenshotEntry(forThread: thread) != nil
        switch await actOnWorkstreamOutcome(item, profile: profile, action: .send, text: words) {
        case .done:
            break
        case .refused:
            return VoiceWorkstreamSend(message: "Hermes couldn't pass that to this workstream just now. Say so, and offer to try again.", passedOn: false)
        case .unknown:
            // It may have gone: counted as passed on, so a retry doesn't
            // send the same words twice.
            return VoiceWorkstreamSend(message: Self.workstreamCallUnknown, passedOn: true, leftContext: leftContext, leftLines: leftLines)
        }
        // A screenshot or photo waiting on the chat goes with the chat's
        // next turn, never into a workstream's session.
        if leftPicture {
            return VoiceWorkstreamSend(message: Self.workstreamCallSent + " " + Self.workstreamCallLeftPicture, passedOn: true, leftContext: leftContext, leftLines: leftLines)
        }
        return VoiceWorkstreamSend(message: Self.workstreamCallSent, passedOn: true, leftContext: leftContext, leftLines: leftLines)
    }

    /// What a workstream gets of `request`. Waiting on the user, it takes
    /// their words as the answer, as they said it: no context with them.
    static func workstreamWords(_ request: String, status: String) -> (words: String, leftContext: Bool, leftLines: [String]) {
        let parts = request.components(separatedBy: WatchBridgeDelegation.contextMarker)
        let leftContext = parts.count > 1 && status == "needs_you"
        let (words, leftLines) = leftContext ? (words: parts[0], left: []) : fittedToWorkstream(request)
        return (words.trimmingCharacters(in: .whitespacesAndNewlines), leftContext, leftLines)
    }

    /// The most a workstream's send takes, as JSON: its plugin reads 16 KB.
    static let workstreamSendBytes = 15_000

    /// `request` with the newest context lines a workstream's send has room
    /// for, and the ones left out, which wait for the next request. Never the
    /// request's own words; what the user said that Hermes may never have got
    /// ("handled separately") goes in first.
    static func fittedToWorkstream(_ request: String) -> (words: String, left: [String]) {
        func size(_ text: String) -> Int {
            (try? JSONSerialization.data(withJSONObject: [text]).count) ?? text.utf8.count
        }
        guard size(request) > workstreamSendBytes,
              let cut = request.range(of: WatchBridgeDelegation.contextMarker) else { return (request, []) }
        let own = String(request[..<cut.lowerBound])
        var room = workstreamSendBytes - size(own + WatchBridgeDelegation.contextMarker)
        // A speaker's words can run over several lines: they go or stay whole.
        var turns: [String] = []
        for line in request[cut.upperBound...].split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if turns.isEmpty || VoicePromptText.speakers.contains(where: { line.hasPrefix($0) }) {
                turns.append(line)
            } else {
                turns[turns.count - 1] += "\n" + line
            }
        }
        var kept: Set<Int> = []
        for handled in [true, false] {
            for index in turns.indices.reversed() where turns[index].hasPrefix("User (handled separately): ") == handled {
                let cost = size(turns[index])
                guard cost <= room else { continue }
                room -= cost
                kept.insert(index)
            }
        }
        let left = turns.indices.filter { !kept.contains($0) }
            .map { turns[$0].trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
        guard !kept.isEmpty else { return (own, left) }
        return (own + WatchBridgeDelegation.contextMarker + kept.sorted().map { turns[$0] }.joined(separator: "\n"), left)
    }

    /// What a workstream's call is told when its request went with no
    /// answer back.
    static let workstreamCallUnknown = "Hermes didn't answer whether this workstream got that, and it may have. Tell the user, and don't send it again unless they ask: its chat in the Work panel shows whether it went in."

    /// Added when a picture waits on the workstream's chat: the request
    /// went without it.
    static let workstreamCallLeftPicture = "The screenshot or photo waiting in the chat didn't go with it: a workstream takes only words. Tell the user Hermes didn't see it with this request, and don't guess what it shows."

    /// What a workstream's call is told once its request went in. Its
    /// answer case needs notifier 0.141.1 (#618), which ships with it: an
    /// older plugin queues the words behind the question instead.
    static let workstreamCallSent = "Sent to this workstream, in its own session: if it was waiting on the user's answer to its question, this answers it; if it was waiting on an approval, this waits until the user answers that in its chat or on its card; if it was working, Hermes takes this as an interrupt and keeps its work so far; otherwise it starts on it now. Its reply shows in the workstream's chat and its bot's Work panel, not on this call, so don't guess it."

    /// Sends a voice job's adopt, and once more after `wait` if that one
    /// fails: a dropped request would leave the job out of the panel for
    /// good. Only while `stillCurrent` (the dashboard the job was made on;
    /// the client's transport reads the current one). How many were sent.
    @discardableResult
    static func adoptOnce(stillCurrent: () -> Bool, send: () async throws -> Void, wait: () async -> Void,
                          failed: (Int, Error) -> Void) async -> Int {
        var sent = 0
        for attempt in 1...2 {
            guard stillCurrent() else { return sent }
            sent += 1
            do {
                try await send()
                return sent
            } catch {
                failed(attempt, error)
                if attempt == 1 { await wait() }
            }
        }
        return sent
    }

    /// Whether an adopt still goes to the dashboard its job was made on:
    /// never once the app moved to another, or is gone.
    nonisolated static func sameDashboard(madeOn: UUID?, now: UUID?, appAlive: Bool) -> Bool {
        appAlive && now == madeOn
    }

    /// The call a job is kept as ("phone" or "watch"), or nil when none is
    /// sent: a plugin that doesn't keep bot work (`work-adopt`), or no session.
    nonisolated static func voiceJobAdoptVia(plugin: NotifierPluginStatus, sessionID: String, fromWatch: Bool) -> String? {
        guard plugin.reports(BotWorkstreamsClient.adoptCapability), !sessionID.isEmpty else { return nil }
        return fromWatch ? "watch" : "phone"
    }

    /// Whether the host's plugin serves Edit Bot > Work.
    var servesBotWorkSettings: Bool { notifierPlugin.reports(BotWorkSettingsClient.capability) }

    /// Made on the runtime in scope, and its requests stay on that
    /// runtime's bridge, as `botWorkClient`'s do.
    func botWorkSettingsClient(profile: String) -> BotWorkSettingsClient {
        let runtime = shownRuntime
        return BotWorkSettingsClient(
            profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter,
            request: { [weak runtime] path, method, body in
                guard let bridge = runtime?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 30_000)
            }
        )
    }

    /// A bot's work settings, or nil when they couldn't be read.
    func loadBotWorkSettings(profile: String) async -> BotWorkSettings? {
        guard servesBotWorkSettings, isConnected else {
            botWorkLogger.notice("Work settings not read: \(self.servesBotWorkSettings ? "not connected" : "plugin doesn't serve them", privacy: .public)")
            return nil
        }
        do {
            return try await botWorkSettingsClient(profile: profile).load()
        } catch {
            botWorkLogger.notice("Reading the work settings failed: \(String(describing: type(of: error)), privacy: .public) \(LogRedaction.describing(error), privacy: .public)")
            return nil
        }
    }

    /// Saves the user's change to a bot's work settings; the settings as the
    /// plugin keeps them now, or nil when it didn't save. Turning the
    /// coordinator on or off shows in the Bot Chat on its next read.
    func saveBotWorkSettings(_ settings: BotWorkSettings, from old: BotWorkSettings,
                             profile: String) async -> BotWorkSettings? {
        let change = settings.change(from: old)
        guard !change.isEmpty else { return settings }
        guard servesBotWorkSettings, isConnected else { return nil }
        // How many are free follows from both: the old number goes as the
        // change is sent, and the bot's work is read again whatever comes of
        // it, since one with no answer may have been saved.
        func movesFree(_ new: BotWorkSettings) -> Bool { new.policy != old.policy || new.maxRunning != old.maxRunning }
        if movesFree(settings) { botWork.beginLimitSave(profile) }
        let epoch = botWork.mark(profile).epoch
        let saved = try? await botWorkSettingsClient(profile: profile).save(change)
        // The answer may carry another device's change too. After a server
        // change it's that server's list, which this says nothing about.
        if botWork.mark(profile).epoch == epoch {
            if movesFree(settings) { botWork.endLimitSave(profile) }
            if movesFree(settings) || saved.map(movesFree) == true {
                botWork.noteAction(profile)
                Task { await refreshBotWork(profile: profile, afterAction: true) }
            }
        }
        guard let saved, settings.confirmsWatchBudget(saved, from: old),
              settings.confirmsAutoSendLimit(saved, from: old) else { return nil }
        return saved
    }

    /// Asks the host to try a bot's saved decision model; nil when the host
    /// couldn't be asked.
    func testDecisionModel(profile: String) async -> DecisionModelTest? {
        guard servesBotWorkSettings, isConnected else { return nil }
        return try? await botWorkSettingsClient(profile: profile).testDecisionModel()
    }

    /// A bot's work as read. The open chat's title reads it too (a
    /// workstream's chat takes its task's title), and the chat screen
    /// watches only AppState, so it's told when that changes.
    private func setBotWork(_ snapshot: BotWorkSnapshot) {
        whileKeepingTitle { botWork.set(snapshot) }
        // An open workstream's chat shows its checklist as its Tasks line.
        refreshOpenChatsWorkPlan()
    }

    /// Whether the bots' work in scope is the chat on screen's dashboard's:
    /// only then can the open chat be one of its workstreams. Another
    /// combined dashboard's roster read (its own runtime in scope) leaves
    /// the open chat's title and Tasks line alone.
    var botWorkIsTheChatOnScreens: Bool { chatOnScreenIsInScope }

    /// `refreshWorkPlan` when the work in scope is the open chat's.
    private func refreshOpenChatsWorkPlan() {
        guard botWorkIsTheChatOnScreens else { return }
        refreshWorkPlan()
    }

    /// Runs a change to the bots' work and tells the chat screen when the
    /// open chat's task title changed with it.
    func whileKeepingTitle(_ change: () -> Void) {
        // A workstream kept beside the chat, or in a window of its own, draws
        // its bot's words as cards once the host has proved them.
        let kept = backgroundChats.filter { isKeptChat($0) }
        let proved = kept.map { keptChatCoordinatorRows($0) }
        defer { if proved != kept.map({ keptChatCoordinatorRows($0) }) { objectWillChange.send() } }
        guard botWorkIsTheChatOnScreens else { return change() }
        let receipts = activeWorkstream?.item.coordinatorRows
        let before = activeWorkstream?.item.shownTitle
        let stoppable = workstreamStoppedByComposer != nil
        change()
        // Its title and the composer's Stop both read the open workstream.
        if receipts != activeWorkstream?.item.coordinatorRows || activeWorkstream?.item.shownTitle != before || (workstreamStoppedByComposer != nil) != stoppable {
            objectWillChange.send()
        }
    }

    /// Shows the bot's kept work first, then asks the plugin again. Quiet
    /// when it can't: the strip keeps what it showed. One read per bot at a
    /// time, so the strip and the panel showing it never race.
    func refreshBotWork(profile: String, afterAction: Bool = false) async {
        guard servesBotWorkstreams else { return }
        let answers = screenAnswers(profile: profile)
        let client = botWorkClient(profile: profile)
        if botWork.snapshot(profile) == nil, var kept = client.kept(in: answers) {
            kept.isKept = true
            setBotWork(kept)
        }
        guard isConnected else {
            botWork.noteUnread(profile)
            return
        }
        guard botWork.beginReading(profile) else {
            // The read under way predates the action, so it's dropped: it
            // reads again when it's done, and the row shows what came after.
            if afterAction { botWork.readAgain(profile) }
            return
        }
        defer { botWork.endReading(profile) }
        repeat {
            let mark = botWork.mark(profile)
            do {
                let listed = try await client.list(keptIn: answers, holding: botWork.snapshot(profile))
                // Read before a server change or an action on this bot: the
                // next read has what came after.
                guard botWork.isCurrent(mark, profile: profile) else { continue }
                setBotWork(listed)
                botWork.noteListRead(profile)
            } catch {
                // Kept as it was; the next refresh asks again. With nothing
                // kept, the panel says it couldn't be read.
                if botWork.isCurrent(mark, profile: profile) { botWork.noteUnread(profile) }
            }
        } while botWork.takeReadAgain(profile)
    }

    /// The user's own action on a workstream, straight to it: Reply, Stop,
    /// Continue or Check first. No Bot Chat turn; the coordinator sees it
    /// in its next note. True when the plugin did it.
    @discardableResult
    func actOnWorkstream(_ item: BotWorkItem, profile: String, action: BotWorkItem.Action, text: String? = nil,
                         requestID: String? = nil) async -> Bool {
        await actOnWorkstreamOutcome(item, profile: profile, action: action, text: text, requestID: requestID) == .done
    }

    enum WorkstreamActOutcome: Equatable {
        case done
        /// Not sent, or the plugin answered that it didn't.
        case refused
        /// Sent, with no answer back (a timeout, a dropped connection): the
        /// plugin may have done it.
        case unknown
    }

    /// An action whose request may have reached the plugin though no answer
    /// came back (#3337's review).
    /// What a Work-panel row says after an action that didn't come back
    /// done. One that may have gone in (a timeout, a gateway's 504) says
    /// so before any detail, so the row doesn't urge the retry the call is
    /// told to hold back (#3337's and #3346's reviews); a refusal shows the
    /// plugin's own words.
    nonisolated static func workstreamActRefusal(_ error: Error, action: BotWorkItem.Action? = nil) -> String {
        if workstreamActMayHaveLanded(error) {
            if action == .retryNotification {
                // It goes to the Bot Chat; the work's own chat never shows it.
                return AppLocalization.string("No answer from this bot’s work. The Bot Chat shows whether the notice went in.", table: .bots)
            }
            return AppLocalization.string("No answer from this bot's work. Its chat shows whether it went in.")
        }
        if case DashboardTicketBridgeError.http(_, let detail) = error, !detail.isEmpty { return detail }
        return AppLocalization.string("Couldn't reach this bot's work. Try again in a moment.")
    }

    nonisolated static func workstreamActMayHaveLanded(_ error: Error) -> Bool {
        switch error {
        case DashboardTicketBridgeError.answeredAfterSwitch, is CancellationError:
            return true
        case DashboardTicketBridgeError.http(let status, _):
            return status == 0 || status == 408 || status == 502 || status == 504
        case let error as URLError:
            return error.code == .timedOut || error.code == .networkConnectionLost
        default:
            return false
        }
    }

    /// The same, saying whether an action that failed may have landed.
    func actOnWorkstreamOutcome(_ item: BotWorkItem, profile: String, action: BotWorkItem.Action, text: String? = nil,
                                requestID: String? = nil) async -> WorkstreamActOutcome {
        guard botWork.begin(item.ref, profile: profile) else { return .refused }
        defer { botWork.end(item.ref, profile: profile) }
        botWork.setRefusal(nil, profile: profile)
        // A list read while this is on its way may predate it: it's dropped.
        botWork.noteAction(profile)
        let mark = botWork.mark(profile)
        var outcome = WorkstreamActOutcome.refused
        do {
            // The notice the card showed: one sent or replaced since is refused.
            let noticeID = action == .retryNotification ? item.retryNoticeID : nil
            let updated = try await botWorkClient(profile: profile).act(ref: item.ref, action: action, text: text,
                                                                         requestID: requestID, noticeID: noticeID)
            // A call's job stopped here is stopped for its call too, not
            // settled as finished when its session goes quiet: the stop went
            // in, even if the server changed meanwhile.
            if action == .stop, !item.call.isEmpty {
                voiceBackgroundJobSupervisor.stoppedFromWorkPanel(sessionID: item.sessionID)
            }
            // After a server change the row isn't this server's (the plugin did it all the same).
            guard botWork.mark(profile).epoch == mark.epoch else { return .done }
            botWork.noteAction(profile)
            if let updated {
                whileKeepingTitle {
                    botWork.replace(updated, profile: profile, reopened: action == .reopen)
                    botWork.fileResolved(updated, profile: profile)
                }
                refreshOpenChatsWorkPlan()
            }
            Haptics.success()
            // The buttons free up now; the list is read again behind them.
            Task { await refreshBotWork(profile: profile, afterAction: true) }
            if action == .resolve || action == .reopen {
                // One that needed the user leaves the Needs you list too, or
                // is back on it (on the screen's runtime).
                Task { await self.actAcrossAwaits(onRuntime: self.runtimeOnScreen) { await self.refreshNeedsYou() } }
            }
            return .done
        } catch {
            outcome = Self.workstreamActMayHaveLanded(error) ? .unknown : .refused
            // After a server change the refusal isn't this server's either.
            guard botWork.mark(profile).epoch == mark.epoch else { return outcome }
            botWork.setRefusal(Self.workstreamActRefusal(error, action: action), profile: profile, ref: item.ref)
        }
        Haptics.warning()
        // The refusal shows now; the row is read again behind it.
        Task { await refreshBotWork(profile: profile, afterAction: true) }
        if outcome == .unknown, action == .resolve || action == .reopen {
            // It may have landed with only its answer lost.
            Task { await self.actAcrossAwaits(onRuntime: self.runtimeOnScreen) { await self.refreshNeedsYou() } }
        }
        return outcome
    }

    /// The user's Approve or Decline on a question the Bot Chat asked them
    /// about its work, from its card in the Work panel: kept by the plugin
    /// as their own answer, with no message typed in the Bot Chat. On a
    /// yes the Bot Chat is told and goes ahead. True when the plugin kept it.
    @discardableResult
    func answerBotQuestion(_ question: BotWorkCoordination.Item, profile: String, approved: Bool) async -> Bool {
        await answerBotQuestion(question, profile: profile, with: approved ? .approve : .decline)
    }

    /// The same with any answer: one of the question's choices too (plugin
    /// 0.189.0+), told to the chat that asked, the Bot Chat or another.
    @discardableResult
    func answerBotQuestion(_ question: BotWorkCoordination.Item, profile: String,
                           with given: BotQuestionAnswer) async -> Bool {
        guard botWork.begin(question.id, profile: profile) else { return false }
        defer { botWork.end(question.id, profile: profile) }
        botWork.setRefusal(nil, profile: profile)
        botWork.noteAction(profile)
        let mark = botWork.mark(profile)
        do {
            try await botWorkClient(profile: profile).answer(question: question.id, with: given)
            guard botWork.mark(profile).epoch == mark.epoch else { return true }
            botWork.noteAction(profile)
            botWork.answer(question.id, with: given, profile: profile)
            // One Hermes saved as another combined dashboard lists it too.
            let twins = combinedHermesTwins(of: activeDashboardID)
            needsYou.dropAnsweredQuestion(question.id, profile: profile, dashboardID: activeDashboardID, alsoOn: twins)
            Haptics.success()
            Task { await refreshBotWork(profile: profile, afterAction: true) }
            // It leaves the Needs you list too (on the screen's runtime).
            Task { await self.actAcrossAwaits(onRuntime: self.runtimeOnScreen) { await self.refreshNeedsYou() } }
            return true
        } catch {
            guard botWork.mark(profile).epoch == mark.epoch else { return false }
            if case DashboardTicketBridgeError.http(_, let detail) = error, !detail.isEmpty {
                botWork.setRefusal(detail, profile: profile, ref: question.id)
            } else {
                botWork.setRefusal(AppLocalization.string("Couldn't reach this bot's work. Try again in a moment."),
                                   profile: profile, ref: question.id)
            }
        }
        Haptics.warning()
        // The refusal shows now; the question is read again behind it.
        Task { await refreshBotWork(profile: profile, afterAction: true) }
        return false
    }

    /// Approve once or deny the approval a workstream's "Needs you" card
    /// shows, as its chat's card would; the chat still offers it too. The
    /// plugin answers it by its request id, in the process the workstream
    /// runs in (Hermes answers a session's approvals only there). When the
    /// workstream's chat is open with that card, its card answers it, so the
    /// card shows the answer. True when Hermes took it.
    @discardableResult
    func answerWorkstreamApproval(_ approval: BotWorkItem.Approval, item: BotWorkItem, profile: String,
                                  approve: Bool) async -> Bool {
        if let message = messages.first(where: { message in
            guard let shown = message.approval, shown.status == .pending || shown.status == .error else { return false }
            return shown.requestId == approval.requestID
        }) {
            let workStore = botWork
            let dashboardID = activeDashboardID
            guard workStore.begin(item.ref, profile: profile) else { return false }
            defer { workStore.end(item.ref, profile: profile) }
            workStore.setRefusal(nil, profile: profile)
            workStore.noteAction(profile)
            let mark = workStore.mark(profile)
            await respondToApproval(messageId: message.id, choice: approve ? "once" : "deny")
            guard activeDashboardID == dashboardID, botWork === workStore, workStore.mark(profile).epoch == mark.epoch else {
                return false
            }
            let status = messages.first { $0.id == message.id }?.approval?.status
            let took = status == .approved || status == .rejected
            if took {
                Haptics.success()
            } else if status == .expired || status == .error {
                Haptics.warning()
                // Gone only when Hermes says so; a failed send leaves it to try again.
                let text = status == .expired
                    ? AppLocalization.string("\(item.ref) isn't waiting on that any more.", table: .bots)
                    : AppLocalization.string("Couldn't reach this bot's work. Try again in a moment.")
                workStore.setRefusal(text, profile: profile, ref: item.ref)
            } else if status == .pending || status == .submitting {
                // The chat's card didn't take it (its send was held back):
                // the tap says so instead of looking dead.
                Haptics.warning()
                workStore.setRefusal(AppLocalization.string("Couldn't reach this bot's work. Try again in a moment."),
                                     profile: profile, ref: item.ref)
            }
            // Otherwise (the chat changed meanwhile) the refresh below says where it is.
            Task { [weak self] in
                guard let self, self.activeDashboardID == dashboardID, self.botWork === workStore,
                      workStore.mark(profile).epoch == mark.epoch else { return }
                await self.refreshBotWork(profile: profile, afterAction: true)
            }
            return took
        }
        return await actOnWorkstream(item, profile: profile, action: approve ? .approve : .deny,
                                     requestID: approval.requestID)
    }

    /// The bot's Resolved list: its first page, or the next one (`more`).
    func loadResolvedWork(profile: String, more: Bool = false) async {
        guard servesBotWorkstreams else { return }
        var list = botWork.resolvedList(profile) ?? BotWorkStore.ResolvedList()
        guard isConnected else {
            // Offline: say so, instead of a spinner nothing will end.
            if !list.isLoading, !list.failed {
                list.failed = true
                botWork.setResolvedList(list, profile: profile)
            }
            return
        }
        guard !list.isLoading else { return }
        // The oldest closed time shown: a last row without one would ask
        // for the first page again, and Show more would never grow.
        let before = more ? list.items.compactMap(\.closedAt).min() : nil
        list.isLoading = true
        list.failed = false
        botWork.setResolvedList(list, profile: profile)
        let mark = botWork.mark(profile)
        do {
            let page = try await botWorkClient(profile: profile).resolved(before: before)
            guard botWork.mark(profile).epoch == mark.epoch else { return }
            // Read before an action on this bot (a reopen it'd put back):
            // read again from the top.
            guard botWork.isCurrent(mark, profile: profile) else {
                var stale = botWork.resolvedList(profile) ?? list
                stale.isLoading = false
                botWork.setResolvedList(stale, profile: profile)
                await loadResolvedWork(profile: profile)
                return
            }
            var now = botWork.resolvedList(profile) ?? list
            let shown = more ? now.items : []
            let refs = Set(shown.map(\.ref))
            now.items = shown + page.items.filter { !refs.contains($0.ref) }
            now.more = page.more
            now.isLoading = false
            // The open chat may be one of these (its title is its task's).
            whileKeepingTitle { botWork.setResolvedList(now, profile: profile) }
        } catch {
            guard botWork.mark(profile).epoch == mark.epoch else { return }
            var now = botWork.resolvedList(profile) ?? list
            now.isLoading = false
            now.failed = true
            botWork.setResolvedList(now, profile: profile)
        }
    }

    /// The bot whose work the open chat is, and the workstream: the bar
    /// over a workstream's chat. Read on the chat's own dashboard, so a
    /// far chat finds its workstream in that dashboard's store, whichever
    /// runtime is in scope; none while its connection is gone.
    var activeWorkstream: (profile: String, item: BotWorkItem)? {
        guard let id = activeSessionId, !id.isEmpty, activeRoomSurface == nil else { return nil }
        return chatOnScreenWorkstream(forSession: [id])
    }

    /// The workstream of the chat on screen whose ids these are, read on
    /// that chat's own dashboard's store (`onChatRuntimeValue`).
    func chatOnScreenWorkstream(forSession ids: Set<String>) -> (profile: String, item: BotWorkItem)? {
        onChatRuntimeValue(unreachable: nil) {
            botWork.workstream(forSession: ids.reduce(into: ids) { $0.formUnion(chatOwnSessionIDs(for: $1)) })
        }
    }

    /// Whether a workstream's chat is the one on screen: its bot's, on its
    /// dashboard, since two can hold a chat of the same id. A resolved one
    /// known only by its chat goes by that and the profile it's open on.
    func isOnScreen(workstream session: String, profile: String, in farDashboardID: UUID?) -> Bool {
        guard farDashboardID == farChatDashboardID, activeRoomSurface == nil else { return false }
        let open = activeWorkstream
        return (open?.item.sessionID ?? activeSessionId) == session
            && Self.profilesMatch(open?.profile ?? farChat?.profile ?? activeProfile, profile)
    }

    /// The open workstream when the composer's Stop stops it: its turn runs
    /// in the plugin, not on this chat's socket, so the plugin stops it.
    var workstreamStoppedByComposer: (profile: String, item: BotWorkItem)? {
        // A managed assignment remains stoppable in Work between gateway turns.
        // Even a late "working" snapshot must not manufacture a running chat.
        guard let open = activeWorkstream, open.item.assignmentState.isEmpty,
              !open.item.isClosed, open.item.actions.contains(.stop) else { return nil }
        return open
    }

    /// A workstream's chat, on its bot's profile, as its link opens it.
    func openWorkstream(_ item: BotWorkItem, profile: String, in dashboardID: UUID? = nil) {
        openWorkstream(session: item.sessionID, profile: profile, in: dashboardID)
    }

    /// The same by its chat's id, for one known only by that (a resolved
    /// one the search found).
    func openWorkstream(session: String, profile: String, in dashboardID: UUID? = nil) {
        guard !session.isEmpty else { return }
        let target = dashboardID ?? (activeDashboardID != dashboardIDOnScreen ? activeDashboardID : nil)
        if let target, target != dashboardIDOnScreen {
            _ = openFarWorkstreamInPlace(session, profile: profile, in: target)
            return
        }
        openAppLink(.session(id: session, profile: profile))
    }

    /// Opens a workstream's hidden chat on another combined dashboard in
    /// place, on its bot's profile through its kept connection, with no switch.
    @discardableResult
    func openFarWorkstreamInPlace(_ sessionID: String, profile: String, in dashboardID: UUID) -> Task<Bool, Never>? {
        guard !sessionID.isEmpty, dashboardID != dashboardIDOnScreen, isInCombinedGroup(dashboardID) else { return nil }
        guard let runtime = keptRuntime(dashboardID, on: profile) else {
            showChatOpenFailure(AppLocalization.string("Couldn't open that chat. Try again."))
            return nil
        }
        ensureKeptPluginReport(for: dashboardID)
        widgetLaunchCoordinator.supersede()
        errorMessage = nil
        let leaves = chatScreenLeaves
        let task = act(onRuntime: runtime) {
            requestOpenSession(sessionID, onFailure: { [weak self] sessionWasNotFound in
                // A restore that failed for now says so in the chat, with a Retry.
                guard let self, !self.openChatOpenFailureCanBeRetried else { return }
                self.showChatOpenFailure(Self.linkedSessionFailureMessage(
                    current: self.errorMessage,
                    sessionWasNotFound: sessionWasNotFound,
                    unavailable: AppLocalization.string("That chat is no longer available.")
                ))
            })
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let opened = await task.value
            // Left while it opened, it lands under the list (`openLinkedSession`).
            if opened || self.openChatOpenFailureCanBeRetried, self.explicitSessionOpenRequestID == nil,
               self.chatScreenLeaves == leaves {
                self.dismissSidebarDrawer()
            }
        }
        return task
    }

    /// Back to the Bot Chat coordinating a workstream. A far workstream
    /// chat's goes back to its bot on its own dashboard, in place, never to
    /// a bot of that name on the one on screen. If its bot isn't in the
    /// kept roster yet, reads the far roster again before giving up.
    func openCoordinator(profile: String) {
        if let dashboardID = farChatDashboardID, !chatOnScreenIsInScope {
            if let bot = Self.linkedBot(named: profile, in: farBotRoster(in: dashboardID)) {
                _ = openFarBotChatInPlace(of: bot, in: dashboardID)
                return
            }
            guard let runtime = farBotChatRuntime(in: dashboardID) else {
                errorMessage = Self.connectToChatWithBotsMessage
                return
            }
            let navigation = chatViewportTransitionGeneration
            let epoch = runtime.botRosterEpoch
            let bridge = keptDashboardRuntimes[dashboardID]?.bridge
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.actAcrossAwaits(onRuntime: runtime) { await self.refreshBotRoster() }
                guard self.keptDashboardRuntimes[dashboardID]?.bridge === bridge,
                      self.keptDashboardRuntimes[dashboardID]?.runtime === runtime,
                      runtime.botRosterEpoch == epoch,
                      self.chatViewportTransitionIsCurrent(generation: navigation) else { return }
                if let bot = Self.linkedBot(named: profile, in: self.farBotRoster(in: dashboardID)) {
                    _ = self.openFarBotChatInPlace(of: bot, in: dashboardID)
                } else {
                    self.showMissingLinkedBot(for: runtime.botModePhase)
                }
            }
            return
        }
        openAppLink(.bot(profile: profile))
    }

    /// Whether a row is one of a bot's workstreams, left out of Chats and
    /// All profiles here, as a Bot Chat is; the search finds them on its own
    /// (BotWorkSearch). Hermes hides an open one; a resolved one is shown
    /// there so Desktop's links open it (notifier #540), so these lists go by
    /// the plugin's list of them.
    func isWorkstreamRow(_ session: SessionSummary) -> Bool {
        botWork.isWorkstream(session)
    }

    /// Each bot whose work this app hasn't read yet, read once as the
    /// roster lands: a resolved workstream is shown in Hermes (notifier
    /// #540), so its chat leaves the Chats list only once its bot's list of
    /// workstreams is known, whether or not its Bot Chat was opened.
    func readUnreadBotsWork() {
        guard servesBotWorkstreams else { return }
        for bot in botRoster where botWork.snapshot(bot.name) == nil {
            Task { await refreshBotWork(profile: bot.name) }
        }
    }

    /// The same for another combined dashboard's bots as its roster lands,
    /// one after another, the hidden ones too: their chats are listed. The
    /// widgets, published with the roster, then leave out what this found.
    func readUnreadBotsWork(on dashboardID: UUID, bots: [BotProfile]) {
        let unread = bots.filter { combinedDashboardBotWork[dashboardID]?[$0.name.lowercased()] == nil }
        guard !unread.isEmpty else { return }
        Task {
            for bot in unread { await refreshCombinedDashboardBotWork(dashboardID, profile: bot.name) }
            publishCombinedWidgetWorkspaces()
        }
    }

    /// Another combined dashboard's workstreams' chats, as far as its bots'
    /// work was read, for Bots Home or for a chat or a search there.
    func knownWorkstreams(on dashboardID: UUID) -> Set<String> {
        (combinedDashboardBotWork[dashboardID] ?? [:]).values
            .reduce(into: workStore(for: dashboardID).workstreamSessionIDs) { $0.formUnion($1.sessionIDs) }
    }

    func isWorkstreamSession(_ id: String) -> Bool {
        botWork.workstreamSessionIDs.contains(id)
    }

    /// A workstream that just became known leaves the lists already shown:
    /// All profiles drops its row, and search and the Chats list redraw without it.
    func workstreamsChanged() {
        if allProfilesCatalog.sessions.contains(where: isWorkstreamRow) {
            allProfilesCatalog.sessions.removeAll(where: isWorkstreamRow)
        } else {
            // Nothing published changed; search's rows are worked out as
            // the Chats screen draws, so it draws again.
            objectWillChange.send()
        }
        // A chat that became a workstream leaves the Chats list, and with it
        // the icon's number and the Sessions tab's dot.
        scheduleAppIconBadgeRefresh()
    }

    // MARK: - Work surface runtime routing

    func workStore(for farDashboardID: UUID?) -> BotWorkStore {
        farDashboardID.map { runtime(for: $0)?.botWork ?? emptyBotWork } ?? botWork
    }

    func workDashboardIsConnected(for farDashboardID: UUID?) -> Bool {
        farDashboardID.map { runtime(for: $0)?.isConnected ?? false } ?? isConnected
    }

    func workDashboardServesWorkstreams(for farDashboardID: UUID?) -> Bool {
        farDashboardID.map { runtime(for: $0)?.notifierPlugin.reports(BotWorkstreamsClient.capability) ?? false }
            ?? servesBotWorkstreams
    }

    func runOnWorkDashboard(_ farDashboardID: UUID?, _ body: @escaping @MainActor () async -> Void) async {
        if let farDashboardID {
            guard let runtime = runtime(for: farDashboardID) else { return }
            await actAcrossAwaits(onRuntime: runtime) { await body() }
        } else {
            await body()
        }
    }

    func readOnWorkDashboard<T>(_ farDashboardID: UUID?, unreachable: T, _ body: () -> T) -> T {
        guard let farDashboardID else { return body() }
        guard let runtime = runtime(for: farDashboardID) else { return unreachable }
        return act(onRuntime: runtime, body)
    }

    func workBotDisplayName(profile: String, work: BotWorkStore, farDashboardID: UUID?) -> String {
        if let name = work.snapshot(profile)?.botName { return name }
        if let farDashboardID {
            return readOnWorkDashboard(farDashboardID, unreachable: farBotName(profile, on: farDashboardID)) {
                profileDisplayName(profile)
            }
        }
        return profileDisplayName(profile)
    }
}
