import ActivityKit
import Foundation
import os
import UIKit

private let liveActivityLog = Logger(subsystem: "com.milim.relay", category: "LiveActivity")

/// How a chat's stream events move a running turn's Lock Screen state
/// (#605). Pure, so the mapping is tested without ActivityKit.
enum LiveTurnProgress {
    /// The next state after `event`, or nil when the event changes nothing
    /// the activity shows.
    static func applying(
        _ event: StreamEvent,
        to state: HermesTurnAttributes.ContentState,
        now: Date = Date()
    ) -> HermesTurnAttributes.ContentState? {
        var next = state
        switch event {
        case .messageStart, .reasoningDelta:
            next.phase = HermesTurnPhase.thinking.rawValue
            next.tool = nil
        case .messageDelta, .messageInterim:
            // Interim commentary is the Codex runtime's only text carrier.
            next.phase = HermesTurnPhase.writing.rawValue
            next.tool = nil
        case .toolStart(_, let name, _, _, _):
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "clarify" {
                next.phase = HermesTurnPhase.input.rawValue
                next.tool = nil
            } else {
                next.phase = HermesTurnPhase.tool.rawValue
                next.tool = HermesToolCategory(toolName: name).rawValue
                next.tools += 1
            }
        case .toolComplete:
            next.phase = HermesTurnPhase.thinking.rawValue
            next.tool = nil
        case .approval:
            next.phase = HermesTurnPhase.approval.rawValue
            next.tool = nil
        case .clarify, .inputPrompt:
            next.phase = HermesTurnPhase.input.rawValue
            next.tool = nil
        case .connection(_, let card):
            // A connect card waits on the user like an input card; its
            // settlement hands the turn back to Hermes.
            if card.isOpen {
                next.phase = HermesTurnPhase.input.rawValue
                next.tool = nil
            } else {
                guard state.turnPhase.waitsOnUser else { return nil }
                next.phase = HermesTurnPhase.thinking.rawValue
            }
        case .approvalWithdrawn, .clarifyExpire, .inputPromptExpire:
            guard state.turnPhase.waitsOnUser else { return nil }
            next.phase = HermesTurnPhase.thinking.rawValue
        case .contextUpdate(_, let percent, _, _):
            guard percent.isFinite else { return nil }
            // Clamped as a Double: Int() traps on a huge value.
            next.context = Int(max(0, min(100, percent.rounded())))
        case .usageTick(_, let context?, _):
            guard context.percent.isFinite else { return nil }
            next.context = Int(max(0, min(100, context.percent.rounded())))
        case .messageComplete:
            return finished(state, .done, now: now)
        case .messageError:
            return finished(state, .failed, now: now)
        case .messageInterrupted:
            return finished(state, .stopped, now: now)
        case .sessionBusy(_, let busy):
            // An approval or answer still pending outlasts an idle report.
            guard !busy, !state.turnPhase.waitsOnUser else { return nil }
            return finished(state, .done, now: now)
        case .sessionInfo(_, let snapshot):
            guard snapshot.running == false, !state.turnPhase.waitsOnUser else { return nil }
            return finished(state, .done, now: now)
        default:
            return nil
        }
        return next == state ? nil : next
    }

    /// The held events that belong to the new turn: those from its
    /// `messageStart` on. Without one, they're the tail of the turn before.
    static func newTurnEvents(_ events: [StreamEvent]) -> [StreamEvent] {
        guard let start = events.lastIndex(where: { event in
            if case .messageStart = event { return true }
            return false
        }) else { return [] }
        return Array(events[start...])
    }

    /// What one live-registry snapshot says about a running turn.
    enum RegistryVerdict: Equatable {
        /// One of the chat's ids is still working, waiting or starting.
        case running
        /// None of them is: the turn may be over.
        case absent
        /// The snapshot says nothing about it: another dashboard or
        /// profile, a turn already ended, or one too new to be in it.
        case unknown
    }

    /// What the gateway's live registry (`session.active_list`) says about
    /// a running turn: whether any of the chat's ids is among the sessions
    /// still working, waiting on the user or starting. Only the snapshot's
    /// own dashboard and profile count (an activity that names neither is
    /// from an older build, and goes by its chat ids), and an absence within
    /// `grace` of the turn's start counts for nothing: a snapshot read just
    /// before the prompt landed can miss it.
    static func registryVerdict(
        attributes: HermesTurnAttributes,
        state: HermesTurnAttributes.ContentState,
        liveSessionIDs: Set<String>,
        profile: String,
        dashboardID: String?,
        now: Date,
        grace: TimeInterval,
        namedOnly: Bool = false
    ) -> RegistryVerdict {
        guard !state.turnPhase.isFinished else { return .unknown }
        // A card the relay started names them in its sealed details (#3605).
        let card = attributes.card
        if let own = card.dashboardID, own != dashboardID { return .unknown }
        // Another combined dashboard's registry settles only the cards that
        // name it: one naming no dashboard is the screen's to settle.
        if namedOnly, card.dashboardID == nil { return .unknown }
        if case .session(_, let own?, _)? = ConduitAppLink(url: card.link), own != profile { return .unknown }
        guard Set(attributes.sessionIDs).isDisjoint(with: liveSessionIDs) else { return .running }
        return now.timeIntervalSince(attributes.startedAt) >= grace ? .absent : .unknown
    }

    /// Absences of running turns' chats from the live registry. One is not
    /// enough to end a turn: a gateway restarting or reloading can serve an
    /// empty or partial registry for a moment. A turn is over once its chat
    /// stays absent from one snapshot to another at least `span` later,
    /// with no snapshot in between that runs it (a burst of reads at the
    /// same moment counts once). An absence older than `staleSpans` spans
    /// (Conduit was away, or on another profile) starts over: the turn
    /// could have run unseen since.
    struct RegistryAbsences {
        /// When each activity's chat was first seen absent, by activity id.
        private var since: [String: Date] = [:]
        static let staleSpans: Double = 4

        /// Where a turn stands after one snapshot.
        enum Outcome: Equatable {
            /// Nothing to do.
            case none
            /// Its chat was just seen absent for the first time: a snapshot
            /// `span` from now settles it.
            case started
            /// Its chat has stayed absent: the turn is over.
            case over
        }

        /// Records `verdict` for activity `id`.
        mutating func record(_ verdict: RegistryVerdict, for id: String, at now: Date, span: TimeInterval) -> Outcome {
            switch verdict {
            case .unknown:
                return .none
            case .running:
                since[id] = nil
                return .none
            case .absent:
                guard let first = since[id], now.timeIntervalSince(first) <= span * Self.staleSpans else {
                    since[id] = now
                    return .started
                }
                return now.timeIntervalSince(first) >= span ? .over : .none
            }
        }

        /// The activity ended: its absence goes with it.
        mutating func forget(_ id: String) {
            since[id] = nil
        }
    }

    static func finished(
        _ state: HermesTurnAttributes.ContentState,
        _ phase: HermesTurnPhase,
        now: Date
    ) -> HermesTurnAttributes.ContentState {
        var next = state
        next.phase = phase.rawValue
        next.tool = nil
        next.endedAt = now.timeIntervalSince1970
        return next
    }
}

/// The Live Activities of turns Conduit sent (#605): started when a prompt
/// is accepted, updated from the chat's stream while Conduit runs, and kept
/// current by the notifier plugin through the relay once Conduit is in the
/// background (the activity's push token is registered there under the
/// chat's ids).
///
/// A turn sent from Conduit for desktop gets one too (#3605): the relay
/// starts it with this iPhone's push-to-start token, which Conduit hands it
/// while "Messages from your computer" is on, and Conduit takes the card
/// over like one of its own once iOS reports it (`activityUpdates`).
@MainActor
final class LiveTurnActivities {
    /// Nil on a Mac, which has no Lock Screen or Dynamic Island for an
    /// iPhone app. ActivityKit is weak-linked (project.yml) because macOS
    /// 14 has none for iPhone and iPad apps, so nothing may touch it there
    /// (issue 1877: Conduit didn't launch on Sonoma).
    static let shared: LiveTurnActivities? = isAvailable ? LiveTurnActivities() : nil
    nonisolated static var isAvailable: Bool { !ProcessInfo.processInfo.isiOSAppOnMac }
    /// Settings > Notifications "Progress on the Lock Screen"; on unless
    /// turned off.
    nonisolated static let enabledDefaultsKey = "conduit.liveActivities.enabled"
    /// Settings > Notifications "Messages from your computer": turns sent
    /// from Conduit for desktop show here too (#3605); on unless turned off.
    nonisolated static let computerTurnsDefaultsKey = "conduit.liveActivities.computerTurns"
    /// An activity nobody updated for this long reads as out of date.
    static let staleAfter: TimeInterval = 15 * 60
    /// A finished turn stays on the Lock Screen this long.
    static let dismissAfterEnd: TimeInterval = 5 * 60

    /// Where a turn's card sits among Conduit's others: iOS orders them on
    /// the Lock Screen by relevance score, highest on top, and puts the
    /// first one started on top when the scores are equal, so a newer turn
    /// would sit under the older, finished ones. The turn's start, in
    /// seconds since 1970, puts the newest on top; every update and end
    /// carries it, and the relay's pushes send the same number (Cao Junyao
    /// 2026-12-19, build 306).
    nonisolated static func relevanceScore(startedAt: Date) -> Double {
        startedAt.timeIntervalSince1970
    }

    private struct Running {
        let activity: Activity<HermesTurnAttributes>
        let sessionIDs: Set<String>
        var state: HermesTurnAttributes.ContentState
        var pushToken: String?
        /// The relay installation that took `pushToken`, through which the
        /// Conduit plugin can update and end the activity by push. It only
        /// counts while it is still this iPhone's installation: turning
        /// notifications off or moving relays drops it.
        var tokenInstallationID: String?
        /// Token whose registration request with the relay is currently in flight,
        /// so `tokenTask` and `registerUnregistered()` don't double-register it.
        var registeringToken: String?
        var tokenTask: Task<Void, Never>?
        var stateTask: Task<Void, Never>?
        /// The last update handed to ActivityKit; each waits for the one
        /// before it, so a burst of events lands in order.
        var updateTask: Task<Void, Never>?
        /// Sends the state the throttle holds once its interval is up.
        var heldTask: Task<Void, Never>?
    }

    /// How long after a turn starts an idle `session.busy` / `session.info`
    /// is not taken as its end.
    static let idleSignalGrace: TimeInterval = 5
    /// How long after a turn starts the live registry's word that its chat
    /// isn't running is not taken as its end.
    nonisolated static let registryGrace: TimeInterval = 30
    /// How long a chat must stay out of the live registry before its turn
    /// is taken as over: two of the chat list's 4-second poll intervals, so
    /// the third absent snapshot in a row ends it.
    nonisolated static let registryAbsenceSpan: TimeInterval = 8

    private var running: [String: Running] = [:]
    private var registryAbsences = LiveTurnProgress.RegistryAbsences()
    /// At most one stream update every 2 seconds per activity.
    private var throttle = LiveActivityUpdateThrottle()
    private var adopted = false
    private var activated = false
    /// This iPhone's push-to-start token for turn cards, once iOS gives it.
    private var startToken: String?
    /// What the relay last took: the token (nil when it was taken back),
    /// through which installation, in which language.
    private var startTokenSent: StartTokenRegistration?
    private var startTokenTask: Task<Void, Never>?

    struct StartTokenRegistration: Equatable {
        var token: String?
        var installationID: String
        var language: String?
    }
    /// Stream events of chats whose prompt is still being submitted: the
    /// gateway can stream before prompt.submit answers, and those events
    /// belong to the activity that starts once it does.
    /// One entry per chat, so submissions to two chats don't clobber each
    /// other.
    private var early: [(sessionIDs: Set<String>, events: [StreamEvent])] = []
    /// Past this, the oldest held events go first.
    private static let earlyLimit = 64
    /// Chats whose submission was never accepted are dropped oldest first.
    private static let earlyChatLimit = 4

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    /// Whether turns sent from the computer start a card: both switches on.
    static var startsComputerTurns: Bool {
        isEnabled && (UserDefaults.standard.object(forKey: computerTurnsDefaultsKey) as? Bool ?? true)
    }

    private init() {
        // Nothing stays held across a suspension: on resuming, its wait
        // would end at once and send a state older than what the relay
        // may have pushed meanwhile.
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { LiveTurnActivities.shared?.sendAllHeld() }
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                LiveTurnActivities.shared?.registerUnregistered()
                // Notifications turned on, another relay, another language.
                LiveTurnActivities.shared?.syncStartToken()
            }
        }
    }

    /// At launch, the background one a start push wakes Conduit for too:
    /// takes over the cards a previous run left, and follows the cards the
    /// relay starts and this iPhone's push-to-start token (#3605).
    func activate() {
        adoptExisting()
        guard !activated else { return }
        activated = true
        Self.follow({ Activity<HermesTurnAttributes>.activityUpdates }) { [weak self] activity in
            self?.arrived(activity)
            return true
        }
        Self.follow({ Activity<HermesTurnAttributes>.pushToStartTokenUpdates }) { [weak self] data in
            self?.startToken = Self.hexToken(data)
            self?.syncStartToken()
            return true
        }
    }

    private nonisolated static let subscribing = DispatchQueue(label: "com.milim.relay.live-activity.subscribing", qos: .userInitiated)

    /// Handed once, from the queue that subscribed to the task that reads it.
    private struct Subscription<Iterator: AsyncIteratorProtocol>: @unchecked Sendable {
        let iterator: Iterator
    }

    /// Hands each of ActivityKit's updates to `each` on the main actor, in
    /// order, until it returns false. Subscribing itself happens off the
    /// main thread: ActivityKit waits there for its own queue, which can be
    /// waiting for the subscription's lock with an update in hand, and iOS
    /// stopped Conduit for a main thread stuck in that wait (0x8BADF00D
    /// "deadlock" on background launches, builds 308 and 313).
    @discardableResult
    nonisolated static func follow<Updates: AsyncSequence>(
        _ updates: @escaping @Sendable () -> Updates,
        _ each: @escaping @MainActor (Updates.Element) async -> Bool
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            // Subscribing runs on a queue of its own, one at a time: a wait
            // there that never ends holds that one thread, none of those
            // Swift's tasks share. Reading what comes doesn't: the crash
            // reports show the wait only while subscribing.
            let subscription = await withCheckedContinuation { (continuation: CheckedContinuation<Subscription<Updates.AsyncIterator>, Never>) in
                subscribing.async { continuation.resume(returning: Subscription(iterator: updates().makeAsyncIterator())) }
            }
            var iterator = subscription.iterator
            do {
                while let update = try await iterator.next() {
                    guard !Task.isCancelled, await each(update) else { return }
                }
            } catch {
                // ActivityKit's sequences don't throw.
            }
        }
    }

    /// A card iOS started: one the relay pushed for a turn sent from the
    /// computer, kept current from here like Conduit's own, or ended at once
    /// when its switch is off. Conduit's own requests are tracked already.
    private func arrived(_ activity: Activity<HermesTurnAttributes>) {
        guard running[activity.id] == nil,
              activity.activityState == .active || activity.activityState == .stale else { return }
        guard activity.attributes.sealed == nil ? Self.isEnabled : Self.startsComputerTurns else {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        // A start the relay sent again (the first never registered) replaces
        // the chat's older card, as a new turn's does.
        for id in matching(Set(activity.attributes.sessionIDs)) {
            finish(id, phase: .stopped, dismissal: .immediate)
        }
        track(activity, state: activity.content.state)
    }

    /// Brings the relay's push-to-start token in line with the switches:
    /// this iPhone's while turns from the computer show, none otherwise (one
    /// an earlier run gave may still be there). Sent again when the relay
    /// installation or the app's language changes; one send at a time.
    func syncStartToken() {
        let language = AppLanguageStore.shared.selection.rawValue
        guard startTokenTask == nil,
              let target = Self.startTokenTarget(
                  startsComputerTurns: Self.startsComputerTurns, token: startToken,
                  installationID: PushNotificationService.shared.installationID, language: language, sent: startTokenSent
              ) else { return }
        let installationID = target.installationID
        let wanted = target.token
        startTokenTask = Task { [weak self] in
            let endBackground = BackgroundTaskHold.begin("conduit.liveActivity.startToken")
            defer { endBackground() }
            let took = await PushNotificationService.shared.setLiveActivityStartToken(wanted, language: language)
            guard let self else { return }
            self.startTokenTask = nil
            // A failed send may still have reached the relay, so what it
            // holds is unknown: the next chance (back on screen, a new
            // token) sends again, not a loop; at once if what the relay
            // should hold changed while it was on its way (the switch, a
            // new token).
            guard took == installationID else {
                self.startTokenSent = nil
                if Self.resendsAfterFailedSend(
                    attempted: target, startsComputerTurns: Self.startsComputerTurns, token: self.startToken,
                    installationID: PushNotificationService.shared.installationID,
                    language: AppLanguageStore.shared.selection.rawValue
                ) { self.syncStartToken() }
                return
            }
            self.startTokenSent = target
            self.syncStartToken()
        }
    }

    /// A prompt is about to be submitted: its chat's events are held until
    /// `turnStarted` (or dropped by the chat's next submission).
    func turnSubmitting(sessionIDs: Set<String>) {
        early.removeAll { !$0.sessionIDs.isDisjoint(with: sessionIDs) }
        guard Self.isEnabled, !sessionIDs.isEmpty else { return }
        if early.count >= Self.earlyChatLimit {
            early.removeFirst()
        }
        early.append((sessionIDs, []))
    }

    /// A prompt Conduit sent was accepted: the turn gets an activity, and an
    /// older one for the same chat ends.
    /// `linkID` is the id the card's tap opens the chat by (its durable
    /// one); the runtime `primaryID` stops resolving once Hermes reaps it.
    func turnStarted(sessionIDs: Set<String>, primaryID: String, linkID: String? = nil, title: String, profile: String?, profileName: String? = nil, glowHex: String? = nil, dashboardID: String? = nil) {
        adoptExisting()
        let held = early.first { !$0.sessionIDs.isDisjoint(with: sessionIDs) }
            .map { LiveTurnProgress.newTurnEvents($0.events) } ?? []
        early.removeAll { !$0.sessionIDs.isDisjoint(with: sessionIDs) }
        guard Self.isEnabled, !sessionIDs.isEmpty, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        for id in matching(sessionIDs) {
            finish(id, phase: .stopped, dismissal: .immediate)
        }
        let attributes = HermesTurnAttributes(
            chatTitle: title,
            startedAt: Date(),
            language: AppLanguageStore.shared.selection.rawValue,
            link: ConduitAppLink.session(id: linkID.flatMap { $0.isEmpty ? nil : $0 } ?? primaryID, profile: profile, dashboard: dashboardID).url,
            sessionIDs: Array(sessionIDs).sorted(),
            profileName: profileName,
            glowHex: glowHex,
            dashboardID: dashboardID
        )
        let state = HermesTurnAttributes.ContentState(phase: .thinking)
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(
                    state: state, staleDate: Date().addingTimeInterval(Self.staleAfter),
                    relevanceScore: Self.relevanceScore(startedAt: attributes.startedAt)
                ),
                pushType: .token
            )
            track(activity, state: state)
            // What streamed while the prompt was being submitted.
            let primary = sessionIDs.contains(primaryID) ? primaryID : sessionIDs.sorted()[0]
            for event in held {
                observe(event, sessionID: primary)
            }
        } catch {
            liveActivityLog.notice("Live Activity not started: \(LogRedaction.message(error), privacy: .public)")
        }
    }

    /// A stream event of the active chat.
    func observe(_ event: StreamEvent, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        if let index = early.firstIndex(where: { $0.sessionIDs.contains(sessionID) }) {
            if early[index].events.count >= Self.earlyLimit {
                early[index].events.removeFirst()
            }
            early[index].events.append(event)
        }
        guard !running.isEmpty else { return }
        for id in matching([sessionID]) {
            guard let entry = running[id] else { continue }
            // An idle snapshot read just as the prompt went out can predate
            // the turn it carries.
            if Self.isIdleSignal(event),
               Date().timeIntervalSince(entry.activity.attributes.startedAt) < Self.idleSignalGrace {
                continue
            }
            guard let next = LiveTurnProgress.applying(event, to: entry.state) else { continue }
            if next.turnPhase.isFinished {
                running[id]?.state = next
                finish(id, phase: next.turnPhase, dismissal: .after(Date().addingTimeInterval(Self.dismissAfterEnd)))
            } else {
                running[id]?.state = next
                // Its stream is live: an absence from the registry (an id
                // that rotated mid-turn) is moot.
                registryAbsences.forget(id)
                switch throttle.offer(next, for: id, at: Date()) {
                case .now:
                    running[id]?.heldTask?.cancel()
                    running[id]?.heldTask = nil
                    update(id, to: next)
                case .at(let due):
                    guard running[id]?.heldTask == nil else { break }
                    running[id]?.heldTask = Task { [weak self] in
                        let wait = max(0, due.timeIntervalSinceNow)
                        do {
                            try await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(250))
                        } catch {
                            return
                        }
                        // Cancelled after its wait ended: a newer task or
                        // send took over.
                        guard !Task.isCancelled else { return }
                        self?.sendHeld(id)
                    }
                }
            }
        }
    }

    /// The newest state held back by the throttle, now its interval is up.
    private func sendHeld(_ id: String) {
        guard running[id] != nil else { return }
        running[id]?.heldTask?.cancel()
        running[id]?.heldTask = nil
        guard let state = throttle.due(for: id, at: Date()) else { return }
        update(id, to: state)
    }

    /// Conduit is leaving the screen: every held state goes now.
    private func sendAllHeld() {
        for id in running.keys where throttle.holds(id) {
            sendHeld(id)
        }
    }

    /// Hands `state` to ActivityKit after the update before it.
    private func update(_ id: String, to state: HermesTurnAttributes.ContentState) {
        guard let entry = running[id] else { return }
        let content = ActivityContent(
            state: state, staleDate: Date().addingTimeInterval(Self.staleAfter),
            relevanceScore: Self.relevanceScore(startedAt: entry.activity.attributes.startedAt)
        )
        let previous = entry.updateTask
        running[id]?.updateTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await entry.activity.update(content)
        }
    }

    /// A full `session.active_list` snapshot of `profile` on `dashboardID`:
    /// a turn whose chat is no longer running there ended without Conduit
    /// seeing it (it finished while Conduit was closed, or in a chat not on
    /// screen, with no relay to end it), so its activity ends as done
    /// instead of counting up for hours, once its chat has stayed out of
    /// the registry for `registryAbsenceSpan` (`RegistryAbsences`).
    /// `liveSessionIDs` are the ids of the rows still working, waiting or
    /// starting. True when a chat was just seen absent for the first time,
    /// so another snapshot `registryAbsenceSpan` from now is needed to
    /// settle it.
    @discardableResult
    func reconcile(liveSessionIDs: Set<String>, profile: String, dashboardID: String?, namedOnly: Bool = false, now: Date = Date()) -> Bool {
        guard !running.isEmpty else { return false }
        var over: [String] = []
        var confirmationNeeded = false
        for (id, entry) in running {
            let verdict = LiveTurnProgress.registryVerdict(
                attributes: entry.activity.attributes,
                state: entry.state,
                liveSessionIDs: liveSessionIDs,
                profile: profile,
                dashboardID: dashboardID,
                now: now,
                grace: Self.registryGrace,
                namedOnly: namedOnly
            )
            switch registryAbsences.record(verdict, for: id, at: now, span: Self.registryAbsenceSpan) {
            case .none: break
            case .started: confirmationNeeded = true
            case .over: over.append(id)
            }
        }
        // Ended only after the walk: finish removes from `running`.
        for id in over {
            // When it ended is unknown: no time shows rather than a wrong one.
            finish(id, phase: .done, dismissal: .after(now.addingTimeInterval(Self.dismissAfterEnd)), endKnown: false)
        }
        return confirmationNeeded
    }

    /// Whether a recovered send should start its own activity: when the
    /// turn is that send's, or when no activity is showing for the chat (a
    /// newer turn's keeps its progress and start time).
    nonisolated static func startsRecoveredActivity(sameTurn: Bool, hasActivity: Bool) -> Bool {
        sameTurn || !hasActivity
    }

    /// Whether a turn for any of these chats already has an activity: a
    /// recovered send then leaves the newer turn's progress and start time
    /// alone (#4122 review).
    func hasActivity(for sessionIDs: Set<String>) -> Bool {
        adoptExisting()
        return !matching(sessionIDs).isEmpty
    }

    /// Conduit stops following `dashboardID`'s turns (its sign-in expired
    /// with no push route to end them, or the user disconnected or signed
    /// out): their activities go now rather than counting up on a turn
    /// nothing will end. `keepingThoseOnRelay` keeps the ones whose push
    /// token this iPhone's current relay installation took, which the
    /// Conduit plugin still ends by push (`endsTurn`).
    func endTurns(ofDashboard dashboardID: String?, keepingThoseOnRelay: Bool = false) {
        adoptExisting()
        let installationID = PushNotificationService.shared.installationID
        let ending = running.filter { _, entry in
            Self.endsTurn(
                activityDashboardID: entry.activity.attributes.card.dashboardID,
                tokenInstallationID: entry.tokenInstallationID,
                ofDashboard: dashboardID,
                keepingThoseOnRelay: keepingThoseOnRelay,
                currentInstallationID: installationID
            )
        }.map(\.key)
        for id in ending {
            finish(id, phase: .stopped, dismissal: .immediate)
        }
    }

    /// Whether `endTurns(ofDashboard:)` ends an activity. Another
    /// dashboard's activities stay, except one started by a build before
    /// `dashboardID`: naming no dashboard, it ends whichever dashboard this
    /// is. That only holds through the upgrade, until the system has ended
    /// those older activities. With `keepingThoseOnRelay`, one whose token
    /// the relay installation still in use took stays too.
    nonisolated static func endsTurn(
        activityDashboardID: String?,
        tokenInstallationID: String?,
        ofDashboard dashboardID: String?,
        keepingThoseOnRelay: Bool,
        currentInstallationID: String?
    ) -> Bool {
        if let own = activityDashboardID, own != dashboardID { return false }
        if keepingThoseOnRelay, let tokenInstallationID, tokenInstallationID == currentInstallationID { return false }
        return true
    }

    /// Lock Screen progress was turned off: every activity goes.
    func endAll() {
        adoptExisting()
        let tracked = Set(running.keys)
        for id in tracked {
            finish(id, phase: .stopped, dismissal: .immediate)
        }
        for activity in Activity<HermesTurnAttributes>.activities where !tracked.contains(activity.id) {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// What the relay should hold now, or nil when it already does or there
    /// is nothing to say: this iPhone's token, in its language, while turns
    /// from the computer show; none once they don't (sent again to a new
    /// installation, since one an earlier run gave may be there). On, with
    /// no token from iOS yet, or with no relay installation, says nothing.
    nonisolated static func startTokenTarget(
        startsComputerTurns: Bool, token: String?, installationID: String?, language: String, sent: StartTokenRegistration?
    ) -> StartTokenRegistration? {
        guard let installationID else { return nil }
        let wanted = startsComputerTurns ? token : nil
        guard wanted != nil || !startsComputerTurns else { return nil }
        let target = StartTokenRegistration(token: wanted, installationID: installationID, language: wanted == nil ? nil : language)
        return target == sent ? nil : target
    }

    /// After a send the relay didn't confirm: whether to send again right
    /// away, because what it should hold is no longer what was attempted.
    /// Compared without what the relay last took, since that is unknown now
    /// (the failed send may have landed): off while a token was on its way
    /// takes it back.
    nonisolated static func resendsAfterFailedSend(
        attempted: StartTokenRegistration, startsComputerTurns: Bool, token: String?, installationID: String?, language: String
    ) -> Bool {
        guard let now = startTokenTarget(
            startsComputerTurns: startsComputerTurns, token: token, installationID: installationID, language: language, sent: nil
        ) else { return false }
        return now != attempted
    }

    /// "Messages from your computer" was turned on or off (#3605): the relay
    /// gets or loses the push-to-start token, and off, the cards it started go.
    func computerTurnsChanged() {
        adoptExisting()
        if !Self.startsComputerTurns {
            for (id, entry) in running where entry.activity.attributes.sealed != nil {
                finish(id, phase: .stopped, dismissal: .immediate)
            }
        }
        syncStartToken()
    }

    /// Every id the chat behind a card linking to `id` answers to, so a
    /// tap still finds a chat whose linked id Hermes no longer knows. Only
    /// cards of `profile` on `dashboardID` count (one naming neither is
    /// from an older build): ids from another workspace say nothing here.
    nonisolated static func sessionIDs(linkedTo id: String, profile: String, dashboardID: String?) -> [String] {
        guard isAvailable else { return [] }
        return sessionIDs(linkedTo: id, profile: profile, dashboardID: dashboardID, in: Activity<HermesTurnAttributes>.activities.map(\.attributes))
    }

    nonisolated static func sessionIDs(linkedTo id: String, profile: String, dashboardID: String?, in cards: [HermesTurnAttributes]) -> [String] {
        guard !id.isEmpty else { return [] }
        return cards.filter { attributes in
            // A card the relay started links by its sealed details (#3605).
            let card = attributes.card
            guard case .session(let linked, let own, _)? = ConduitAppLink(url: card.link), linked == id else { return false }
            if let own, own.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(profile.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame { return false }
            if let owner = card.dashboardID, owner != dashboardID { return false }
            return true
        }.flatMap { $0.sessionIDs.filter { $0 != id } }
    }

    /// Activities a previous run of Conduit started are taken over, so the
    /// stream can still update and end them.
    func adoptExisting() {
        guard !adopted else { return }
        adopted = true
        for activity in Activity<HermesTurnAttributes>.activities where running[activity.id] == nil {
            guard activity.activityState == .active || activity.activityState == .stale else { continue }
            // Left behind by a run that ended before the setting was
            // turned off: it goes instead of being kept up to date.
            guard activity.attributes.sealed == nil ? Self.isEnabled : Self.startsComputerTurns else {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
                continue
            }
            // Finished, but Conduit stopped before ending it.
            if activity.content.state.turnPhase.isFinished {
                let content = ActivityContent(
                    state: activity.content.state, staleDate: nil,
                    relevanceScore: Self.relevanceScore(startedAt: activity.attributes.startedAt)
                )
                // Gone 5 minutes after the turn ended, like any other finish
                // (its start stands in for an unknown end).
                let ended = activity.content.state.endDate ?? activity.attributes.startedAt
                let dismissal = ActivityUIDismissalPolicy.after(ended.addingTimeInterval(Self.dismissAfterEnd))
                Task { await activity.end(content, dismissalPolicy: dismissal) }
                continue
            }
            track(activity, state: activity.content.state)
        }
        registerUnregistered()
    }

    // MARK: - Internals

    private static func isIdleSignal(_ event: StreamEvent) -> Bool {
        switch event {
        case .sessionBusy, .sessionInfo: true
        default: false
        }
    }

    private func matching(_ sessionIDs: Set<String>) -> [String] {
        running.filter { !$0.value.sessionIDs.isDisjoint(with: sessionIDs) }.map { $0.key }
    }

    nonisolated static func hexToken(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func track(_ activity: Activity<HermesTurnAttributes>, state: HermesTurnAttributes.ContentState) {
        let id = activity.id
        let sessionIDs = Set(activity.attributes.sessionIDs)
        // Seed from the activity's current push token so an adopted activity
        // whose token was already issued before relaunch can be registered
        // (and unregistered on end/dismiss) even if pushTokenUpdates doesn't
        // replay it.
        let initialToken = activity.pushToken.map(Self.hexToken)
        let tokenTask = Self.follow({ activity.pushTokenUpdates }) { [weak self] data in
            await self?.register(token: Self.hexToken(data), for: id, sessionIDs: sessionIDs)
            return true
        }
        // Ended or dismissed outside Conduit (swiped away, the system's
        // 8 hours, a push from the relay): stop tracking it and let the
        // relay forget its token.
        let stateTask = Self.follow({ activity.activityStateUpdates }) { [weak self] activityState in
            guard activityState == .ended || activityState == .dismissed else { return true }
            await self?.forget(id)
            return false
        }
        running[id] = Running(
            activity: activity,
            sessionIDs: sessionIDs,
            state: state,
            pushToken: initialToken,
            tokenTask: tokenTask,
            stateTask: stateTask
        )
        throttle.started(id, showing: state, at: Date())
    }

    private func forget(_ id: String) async {
        registryAbsences.forget(id)
        throttle.forget(id)
        guard let entry = running.removeValue(forKey: id) else { return }
        entry.tokenTask?.cancel()
        entry.stateTask?.cancel()
        entry.updateTask?.cancel()
        entry.heldTask?.cancel()
        if let token = entry.pushToken {
            await PushNotificationService.shared.unregisterLiveActivity(token: token)
        }
    }

    private func register(token: String, for id: String, sessionIDs: Set<String>) async {
        guard let entry = running[id],
              Self.shouldStartRegistration(
                  pushToken: entry.pushToken,
                  tokenInstallationID: entry.tokenInstallationID,
                  registeringToken: entry.registeringToken,
                  candidateToken: token
              ) else { return }
        // Finished even if Conduit leaves the screen right after sending:
        // until the relay has the token, nothing from the host can end the
        // activity.
        let endBackground = BackgroundTaskHold.begin("conduit.liveActivity.register")
        defer { endBackground() }
        let previous = entry.pushToken
        running[id]?.pushToken = token
        running[id]?.registeringToken = token
        defer {
            if running[id]?.registeringToken == token {
                running[id]?.registeringToken = nil
            }
        }
        if previous != token { running[id]?.tokenInstallationID = nil }
        if let previous, previous != token {
            await PushNotificationService.shared.unregisterLiveActivity(token: previous)
        }
        let installationID = await PushNotificationService.shared.registerLiveActivity(
            token: token,
            sessionIDs: Array(sessionIDs).sorted(),
            startedAgo: Date().timeIntervalSince(entry.activity.attributes.startedAt)
        )
        // Unless a newer token replaced it meanwhile. One that ended, or
        // was replaced, while the registration was on its way goes again,
        // in case the removal reached the relay first.
        guard running[id]?.pushToken == token else {
            if installationID != nil {
                await PushNotificationService.shared.unregisterLiveActivity(token: token)
            }
            return
        }
        running[id]?.tokenInstallationID = installationID
    }

    /// Whether an activity's token still has to reach the relay: it has
    /// one, no relay installation took it yet, and no registration for it is
    /// already in flight.
    nonisolated static func needsRegistration(
        pushToken: String?,
        tokenInstallationID: String?,
        registeringToken: String? = nil
    ) -> Bool {
        guard let pushToken, tokenInstallationID == nil else { return false }
        return registeringToken != pushToken
    }

    /// Whether a registration attempt for `candidateToken` should start,
    /// deduplicating in-flight and already-completed registrations for the
    /// same token.
    nonisolated static func shouldStartRegistration(
        pushToken: String?,
        tokenInstallationID: String?,
        registeringToken: String?,
        candidateToken: String
    ) -> Bool {
        if registeringToken == candidateToken { return false }
        if pushToken == candidateToken && tokenInstallationID != nil { return false }
        return true
    }

    /// Conduit is back on screen: an activity whose registration didn't
    /// reach the relay (no network, or Conduit was suspended first) tries
    /// again. One whose turn ended meanwhile is ended by the relay at once.
    private func registerUnregistered() {
        for (id, entry) in running {
            guard Self.needsRegistration(
                pushToken: entry.pushToken,
                tokenInstallationID: entry.tokenInstallationID,
                registeringToken: entry.registeringToken
            ), let token = entry.pushToken else { continue }
            let sessionIDs = entry.sessionIDs
            Task { [weak self] in
                await self?.register(token: token, for: id, sessionIDs: sessionIDs)
            }
        }
    }

    private func finish(_ id: String, phase: HermesTurnPhase, dismissal: ActivityUIDismissalPolicy, endKnown: Bool = true) {
        registryAbsences.forget(id)
        // The end goes out at once, with the newest state: nothing held
        // back follows it.
        throttle.forget(id)
        guard let entry = running.removeValue(forKey: id) else { return }
        entry.tokenTask?.cancel()
        entry.stateTask?.cancel()
        entry.heldTask?.cancel()
        var lastState = entry.state.turnPhase.isFinished
            ? entry.state
            : LiveTurnProgress.finished(entry.state, phase, now: Date())
        if !endKnown, !entry.state.turnPhase.isFinished { lastState.endedAt = nil }
        let pendingUpdate = entry.updateTask
        let endBackground = BackgroundTaskHold.begin("conduit.liveActivity.finish")
        Task {
            defer { endBackground() }
            await pendingUpdate?.value
            let content = ActivityContent(
                state: lastState, staleDate: nil,
                relevanceScore: Self.relevanceScore(startedAt: entry.activity.attributes.startedAt)
            )
            await entry.activity.end(content, dismissalPolicy: dismissal)
            if let token = entry.pushToken {
                await PushNotificationService.shared.unregisterLiveActivity(token: token)
            }
        }
    }
}
