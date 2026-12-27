//
//  DiscoveryGuide.swift
//  Conduit
//
//  Introducing a feature where people are, in the chat (Eric, 2026-12-25):
//  a guide shows what it's good for, then where it lives, then only the
//  setup that's missing, and stays with the person to their first success.
//  Conduit for desktop's state/discovery.ts has the same rules.
//
//  A guide offers itself once, in the tips' queue (TipQueue), and is always
//  there again from the chat's menu. It sends nothing, saves nothing on the
//  host by itself and reports nothing anywhere: where someone is in one is
//  kept on this iPhone.
//

import Foundation
import Observation

/// Where someone is in the Workstreams guide.
struct WorkstreamsGuideProgress: Codable, Equatable {
    enum Step: String, Codable {
        case teaser, place, setup, ask, askAgain, open, done

        /// A first try is under way: words in the composer are part of it.
        var isTry: Bool { self == .ask || self == .askAgain }
    }

    var step: Step
    /// The dashboard and the bot it's with.
    var dashboardID: UUID?
    var profile: String
    /// The bot's work there was before the first try, so only what the try
    /// starts counts.
    var known: [String] = []
    /// What the try has started so far, one since put away too. This and the
    /// next are nil in a try kept by a build before them.
    var tried: [String]?
    /// The bot's work wasn't read yet as the try began: the first list to
    /// come is what there was before it.
    var unread: Bool?
    /// It comes up by itself for the next step; not once it was put away.
    var isActive = true
    var startedAt = Date()

    /// A try left for longer than this doesn't come up by itself again.
    static let lasts: TimeInterval = 24 * 60 * 60

    func isWith(_ profile: String, on dashboardID: UUID?) -> Bool {
        self.profile.caseInsensitiveCompare(profile) == .orderedSame && self.dashboardID == dashboardID
    }
}

enum WorkstreamsGuideRules {
    /// What the bot's Hermes says of its workstreams.
    enum Readiness: Equatable {
        case checking, ready, off, plugin, unavailable(String), unknown
    }

    static func readiness(_ settings: BotWorkSettings?) -> Readiness {
        guard let settings else { return .unknown }
        if let reason = settings.unavailable, !reason.isEmpty { return .unavailable(reason) }
        return settings.policy == .off ? .off : .ready
    }

    /// Whether the bot has never run a workstream, going by what the host
    /// answered; nothing is known before that, nor from the phone's copy.
    static func neverUsed(_ snapshot: BotWorkSnapshot?) -> Bool {
        guard let snapshot, !snapshot.isKept, snapshot.isOn else { return false }
        return snapshot.items.isEmpty && snapshot.resolvedCount == 0 && snapshot.knownSessionIDs.isEmpty
    }

    /// The work a try started: the bot's own workstreams that weren't there
    /// before it, in the order they began. One without a chat yet can't be
    /// opened, and the bar leaves it out too.
    static func started(_ items: [BotWorkItem], since known: [String]) -> [BotWorkItem] {
        func number(_ item: BotWorkItem) -> Int { Int(item.ref.drop { !$0.isNumber }) ?? 0 }
        return items.filter { $0.kind == .workstream && $0.fromCall.isEmpty && !$0.sessionID.isEmpty && !known.contains($0.ref) }
            .sorted { number($0) < number($1) }
    }

    /// A try with the bot's work as just read: what it has started, added to
    /// what it had.
    static func withWork(_ progress: WorkstreamsGuideProgress, items: [BotWorkItem]) -> WorkstreamsGuideProgress {
        var next = progress
        if progress.unread == true {
            next.known = items.map(\.ref)
            next.tried = []
            next.unread = nil
            return next
        }
        let before = progress.tried ?? []
        let more = started(items, since: progress.known + before).map(\.ref)
        if !more.isEmpty { next.tried = before + more }
        return next
    }

    /// The step a try is at, by the work it started. Only ever a later one.
    static func step(after progress: WorkstreamsGuideProgress, items: [BotWorkItem]) -> WorkstreamsGuideProgress.Step {
        guard progress.step.isTry else { return progress.step }
        let count = withWork(progress, items: items).tried?.count ?? 0
        return count > 1 ? .open : count == 1 ? .askAgain : progress.step
    }

    /// Where a try goes on when it's asked for again: by what it has started,
    /// one resolved since too, naming none that's gone. One put away goes by
    /// what is still there, or begins anew. Without the bot's work (nil),
    /// nothing can be named yet.
    static func resumed(_ progress: WorkstreamsGuideProgress, items: [BotWorkItem]?) -> WorkstreamsGuideProgress.Step {
        switch progress.step {
        case .done: return .teaser
        case .ask where !progress.isActive || items == nil: return .ask
        case .ask, .askAgain, .open:
            guard let items else { return .askAgain }
            let there = progress.unread == true ? 0 : started(items, since: progress.known).count
            let count = progress.isActive ? withWork(progress, items: items).tried?.count ?? 0 : there
            return count > 1 && there > 0 ? .open : count > 0 ? .askAgain : .ask
        default: return progress.step
        }
    }

    /// A try after one of the bot's workstreams was opened: going back into
    /// one it started was the last thing to learn, once it has started two.
    /// With one there's still the second to ask for.
    static func opened(_ ref: String, in progress: WorkstreamsGuideProgress, items: [BotWorkItem]) -> WorkstreamsGuideProgress {
        guard progress.isActive, progress.step == .askAgain || progress.step == .open else { return progress }
        var next = withWork(progress, items: items)
        let tried = next.tried ?? []
        guard tried.contains(ref), progress.step == .open || tried.count > 1 else { return progress }
        next.step = .done
        return next
    }

    /// The room a guide has over the composer.
    enum Room: Equatable {
        case shown
        /// Words are typed with nothing taking the chat's place (a Mac, a
        /// hardware keyboard, an iPad's floating one): the guide goes and
        /// its room stays, so the messages hold still.
        case held
        /// The keyboard on the screen has the guide's room.
        case given
        /// A draft waits in the composer, the keyboard down.
        case draft
    }

    static func room(typing: Bool, hasWords: Bool, keepsFocusAfterSend: Bool, keyboard: Keyboard) -> Room {
        if keyboard.hasRoom { return .given }
        if typing { return keepsFocusAfterSend || keyboard.neverCame ? .held : .shown }
        return hasWords ? .draft : .shown
    }

    /// The on-screen keyboard and the guide's room. The room goes as the
    /// keyboard comes, never at the tap before it (the messages went down
    /// behind the guide, then jumped up over the keyboard), and is back as
    /// the keyboard goes, unless words stay or were just sent.
    struct Keyboard: Equatable {
        /// Up, or on its way.
        private(set) var isUp = false
        private(set) var hasRoom = false
        /// Typing for a moment, and none came: an iPad's floating one takes
        /// no room, and says nothing.
        private(set) var neverCame = false
        /// The words went as the keyboard did: they were sent. The room waits
        /// for the turn to start, so the guide doesn't flash in between.
        private(set) var waitsForTurn = false
        private var wordsWentAt: Date?

        mutating func comes(typing: Bool, keepsFocusAfterSend: Bool) {
            isUp = true
            takeRoom(typing: typing, keepsFocusAfterSend: keepsFocusAfterSend)
        }

        mutating func goes(typing: Bool, hasWords: Bool, now: Date = Date()) {
            isUp = false
            neverCame = false
            // Still said to be typing: what becomes of the words comes next.
            if !(typing && hasWords) { giveBack(now) }
        }

        mutating func typingChanged(_ typing: Bool, keepsFocusAfterSend: Bool, now: Date = Date()) {
            neverCame = false
            if typing {
                takeRoom(typing: true, keepsFocusAfterSend: keepsFocusAfterSend)
            } else if !isUp {
                giveBack(now)
            }
        }

        mutating func wordsWent(now: Date = Date()) { wordsWentAt = now }

        mutating func didntCome() { if !isUp { neverCame = true } }

        mutating func stopWaitingForTurn() {
            guard waitsForTurn else { return }
            waitsForTurn = false
            if !isUp { hasRoom = false }
        }

        private mutating func takeRoom(typing: Bool, keepsFocusAfterSend: Bool) {
            guard isUp, typing, !keepsFocusAfterSend else { return }
            hasRoom = true
            waitsForTurn = false
        }

        private mutating func giveBack(_ now: Date) {
            guard hasRoom, !waitsForTurn else { return }
            if let wordsWentAt, now.timeIntervalSince(wordsWentAt) < 0.5 { waitsForTurn = true } else { hasRoom = false }
        }
    }
}

/// The Workstreams guide's name in the tips' queue.
enum WorkstreamsGuide {
    static let id = "WorkstreamsGuide"
}

/// The guides as this iPhone has them: what's done, where a try is, and one
/// asked for by name.
@MainActor
@Observable
final class DiscoveryGuides {
    static let shared = DiscoveryGuides()
    nonisolated static let doneKey = "conduit.guides.workstreams.done"
    nonisolated static let progressKey = "conduit.guides.workstreams.progress"

    @ObservationIgnored private let defaults: UserDefaults
    /// It has offered itself: tried, put away, or typed over.
    private(set) var isDone: Bool
    private(set) var progress: WorkstreamsGuideProgress?
    /// Asked for from the chat's menu; each time its own.
    private(set) var asked: UUID?
    /// Its drawing stands where the bot's own bar does.
    var showsDrawing = false
    /// The bot a session's guide leads to, whose chat takes up there with
    /// what the session's had read.
    @ObservationIgnored var leadsTo: (profile: String, readiness: WorkstreamsGuideRules.Readiness)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDone = defaults.bool(forKey: Self.doneKey)
        progress = defaults.data(forKey: Self.progressKey).flatMap { try? JSONDecoder().decode(WorkstreamsGuideProgress.self, from: $0) }
    }

    func finish() {
        guard !isDone else { return }
        isDone = true
        defaults.set(true, forKey: Self.doneKey)
    }

    func keep(_ next: WorkstreamsGuideProgress?) {
        progress = next
        if let next, let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: Self.progressKey)
        } else {
            defaults.removeObject(forKey: Self.progressKey)
        }
    }

    /// The try with this bot, while it's recent.
    func progress(with profile: String, on dashboardID: UUID?, now: Date = Date()) -> WorkstreamsGuideProgress? {
        guard let progress, progress.isWith(profile, on: dashboardID),
              now.timeIntervalSince(progress.startedAt) < WorkstreamsGuideProgress.lasts else { return nil }
        return progress
    }

    func ask() { asked = UUID() }

    /// As on a phone that has never seen a guide.
    func resetForTesting() {
        keep(nil)
        defaults.removeObject(forKey: Self.doneKey)
        isDone = false
        leadsTo = nil
        showsDrawing = false
    }

    /// One of the bot's workstreams is on screen, with its work as last read.
    func noteOpened(_ ref: String, of profile: String, on dashboardID: UUID?, items: [BotWorkItem]) {
        guard let kept = progress(with: profile, on: dashboardID) else { return }
        let next = WorkstreamsGuideRules.opened(ref, in: kept, items: items)
        if next != kept { keep(next) }
    }
}
