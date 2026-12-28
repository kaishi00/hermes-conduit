//
//  AppState+BotsReadSync.swift
//  Conduit
//
//  Bot Chats and group chats read on one device read on the others (issue
//  5584). Hermes keeps no read watermark for either (a Bot Chat is hidden
//  from its listings, a room has its own log), so the notifier plugin does
//  (`/bots/read`): this device sends what the user reads here and takes up
//  what they read elsewhere, into the watermarks Bots Home's dots, the tabs'
//  dots and the app icon's number already follow (AppState+BotsHomeUnread).
//

import Foundation

/// One dashboard's exchange of reads with its host.
@MainActor
final class BotsReadSync {
    static let capability = "bots-read"
    static let path = "/api/plugins/conduit_push/bots/read"
    /// The least time between two sends, so a chat on screen while its turn
    /// runs, noted read at every listing, doesn't send each time.
    static let sendGap: TimeInterval = 5

    /// The dashboard what's below is about: a switch refills the runtime.
    private var dashboardID: UUID?
    /// The exchange on its way; another asked for meanwhile follows it.
    fileprivate var running = false
    fileprivate var again = false
    fileprivate var scheduled: Task<Void, Never>?
    fileprivate var lastAt: Date?
    /// The newest event of each room noted read since launch.
    fileprivate var notedRooms: [String: Int] = [:]
    /// When the host last answered.
    fileprivate(set) var answeredAt: Date?

    /// Starts over on another dashboard than the last exchange's.
    fileprivate func take(_ dashboardID: UUID?) {
        guard self.dashboardID != dashboardID else { return }
        self.dashboardID = dashboardID
        (lastAt, answeredAt, notedRooms) = (nil, nil, [:])
    }

    /// What the host keeps: when each Bot Chat was read (the host's clock)
    /// by its bot's lowercased profile name, and each room's newest event
    /// read.
    struct Reads: Equatable {
        var bots: [String: TimeInterval] = [:]
        var rooms: [String: Int] = [:]

        init(bots: [String: TimeInterval] = [:], rooms: [String: Int] = [:]) {
            self.bots = bots
            self.rooms = rooms
        }

        /// Nil when it isn't the route's answer.
        init?(_ answer: [String: Any]) {
            guard answer["ok"] as? Bool == true, let bots = answer["bots"] as? [String: Any],
                  let rooms = answer["rooms"] as? [String: Any] else { return nil }
            for (name, value) in bots {
                guard let at = (value as? NSNumber)?.doubleValue, at.isFinite, at > 0 else { continue }
                self.bots[name.lowercased()] = at
            }
            for (id, value) in rooms {
                guard let seq = (value as? NSNumber)?.intValue, seq >= 0 else { continue }
                self.rooms[id] = seq
            }
        }
    }

    /// The reads to send, as the route takes them. How long ago, not when:
    /// this device's clock may not be the host's.
    static func body(bots: [String: TimeInterval], rooms: [String: Int], now: Date) -> [String: Any] {
        ["bots": bots.mapValues { max(0, now.timeIntervalSince1970 - $0) }, "rooms": rooms]
    }
}

extension AppState {
    /// The user read this hosted room up to `seq`, in the ledger of the
    /// dashboard acted on.
    func noteRoomRead(_ roomID: String, seq: Int) {
        botsReadSync(of: shownRuntime).notedRooms[roomID] = seq
        updateChatReadState {
            $0.markRoomSeen(roomID: roomID, seq: seq)
            $0.keepUnsentRoomRead(roomID, seq: seq)
        }
        sendBotsReadSoon()
    }

    /// Whether the room on screen up to `seq` is still to be noted: newer
    /// than its watermark, or only seeded as read here, which the user's
    /// other devices don't know of. Once per launch at each event.
    func isRoomReadNew(_ roomID: String, seq: Int) -> Bool {
        seq > chatReadState.roomSeenSeq(roomID) ?? Int.min
            || seq > botsReadSync(of: shownRuntime).notedRooms[roomID] ?? Int.min
    }

    /// Sends what was just read on the dashboard acted on: at once, or once
    /// `BotsReadSync.sendGap` since its last exchange has passed.
    func sendBotsReadSoon() {
        let runtime = shownRuntime
        let sync = botsReadSync(of: runtime)
        guard botsReadBridge(for: runtime) != nil, sync.scheduled == nil else { return }
        let wait = sync.lastAt.map { min(BotsReadSync.sendGap, BotsReadSync.sendGap - Date().timeIntervalSince($0)) } ?? 0
        // Off the scope this runs in: the exchange names its runtime itself.
        sync.scheduled = RuntimeScope.$runtime.withValue(nil) {
            RuntimeScope.$dashboardID.withValue(nil) {
                Task { @MainActor [weak self, weak runtime] in
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    guard let runtime else { return }
                    runtime.botsReadSync.scheduled = nil
                    await self?.syncBotsRead(on: runtime)
                }
            }
        }
    }

    /// Exchanges reads with the dashboard on screen and the other combined
    /// ones. One that answered less than `maxAge` ago is left at that.
    func syncBotsReadEverywhere(maxAge: TimeInterval = 0) async {
        let others = keptDashboardRuntimes.filter { isInCombinedGroup($0.key) && $0.key != dashboardIDOnScreen }
        for id in others.keys { ensureKeptPluginReport(for: id) }
        for runtime in [runtimeOnScreen] + others.values.map(\.runtime) {
            if let at = botsReadSync(of: runtime).answeredAt, maxAge > 0, Date().timeIntervalSince(at) < maxAge { continue }
            await syncBotsRead(on: runtime)
        }
    }

    /// Sends what waits for this dashboard's host, if anything does, and
    /// takes up what it keeps. A failure leaves the reads waiting, saved
    /// with the ledger, for the next exchange.
    func syncBotsRead(on runtime: DashboardRuntime) async {
        let sync = botsReadSync(of: runtime)
        guard !sync.running else {
            sync.again = true
            return
        }
        sync.running = true
        defer { sync.running = false }
        repeat {
            sync.again = false
            guard let bridge = botsReadBridge(for: runtime) else { return }
            let dashboardID = self.dashboardID(of: runtime)
            sync.take(dashboardID)
            sync.lastAt = Date()
            let ledger = runtime.chatReadState.ledger
            let (bots, rooms) = (ledger.unsentBotReads, ledger.unsentRoomReads)
            let sends = !bots.isEmpty || !rooms.isEmpty
            let answer = try? await bridge.requestJSON(
                path: BotsReadSync.path, method: sends ? "POST" : "GET",
                body: sends ? BotsReadSync.body(bots: bots, rooms: rooms, now: chatReadStateNow()) : nil)
            // Switched, signed in again or let go meanwhile: the reads wait
            // in that dashboard's ledger.
            guard let answer, let reads = BotsReadSync.Reads(answer), botsReadBridge(for: runtime) === bridge,
                  self.dashboardID(of: runtime) == dashboardID else { continue }
            sync.answeredAt = Date()
            takeUpBotsRead(reads, sentBots: bots, sentRooms: rooms, on: runtime)
        } while sync.again
    }

    /// Moves the dashboard's watermarks to what the host keeps. A bot or
    /// room with none here yet is left to its seed, which starts it read.
    func takeUpBotsRead(_ reads: BotsReadSync.Reads, sentBots: [String: TimeInterval] = [:],
                        sentRooms: [String: Int] = [:], on runtime: DashboardRuntime) {
        let far = runtime === runtimeOnScreen ? nil : dashboardID(of: runtime)
        let state = runtime.chatReadState
        var seen: [(ids: Set<String>, at: Date)] = []
        for bot in far.map({ farBotRoster(in: $0) }) ?? shownBotRoster {
            guard let at = reads.bots[bot.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] else { continue }
            let ids = botChatReadIDs(bot, dashboardID: far)
            guard let known = state.botChatSeenTime(for: ids), known < at else { continue }
            seen.append((ids, Date(timeIntervalSince1970: at)))
        }
        let rooms = reads.rooms.filter { id, seq in state.roomSeenSeq(id).map { $0 < seq } ?? false }
        act(onRuntime: runtime) {
            updateChatReadState { state in
                state.settleUnsentReads(bots: sentBots, rooms: sentRooms)
                for bot in seen { state.markBotChatSeen(sessionIDs: bot.ids, at: bot.at) }
                for (id, seq) in rooms { state.markRoomSeen(roomID: id, seq: seq) }
            }
        }
        // Another dashboard's dots publish nothing of their own on screen.
        if far != nil, !seen.isEmpty || !rooms.isEmpty { objectWillChange.send() }
    }

    private func botsReadSync(of runtime: DashboardRuntime) -> BotsReadSync {
        runtime.botsReadSync.take(dashboardID(of: runtime))
        return runtime.botsReadSync
    }

    /// Where a dashboard's reads go: its own bridge, once its plugin says it
    /// keeps them. Nil for a runtime that is no dashboard's, and while a
    /// switch hasn't loaded the new dashboard's ledger yet.
    private func botsReadBridge(for runtime: DashboardRuntime) -> DashboardTicketBridge? {
        guard runtime.notifierPlugin.reports(BotsReadSync.capability) else { return nil }
        if runtime === runtimeOnScreen {
            return chatReadStateDashboardID == dashboardIDOnScreen ? runtime.dashboardTicketBridge : nil
        }
        return dashboardID(of: runtime).flatMap { keptDashboardRuntimes[$0]?.bridge }
    }
}
