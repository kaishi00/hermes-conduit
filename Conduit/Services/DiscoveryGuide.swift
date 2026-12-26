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
    /// before it, in the order they began.
    static func started(_ items: [BotWorkItem], since known: [String]) -> [BotWorkItem] {
        func number(_ item: BotWorkItem) -> Int { Int(item.ref.drop { !$0.isNumber }) ?? 0 }
        return items.filter { $0.kind == .workstream && $0.fromCall.isEmpty && !known.contains($0.ref) }
            .sorted { number($0) < number($1) }
    }

    /// The step a try is at, by the work it started. Only ever a later one.
    static func step(after progress: WorkstreamsGuideProgress, items: [BotWorkItem]) -> WorkstreamsGuideProgress.Step {
        guard progress.step.isTry else { return progress.step }
        let count = started(items, since: progress.known).count
        return count > 1 ? .open : count == 1 ? .askAgain : progress.step
    }

    /// Where a try left midway goes on: by the work it has now, since some
    /// may be resolved.
    static func resumed(_ progress: WorkstreamsGuideProgress, items: [BotWorkItem]) -> WorkstreamsGuideProgress.Step {
        switch progress.step {
        case .askAgain, .open:
            let count = started(items, since: progress.known).count
            return count > 1 ? .open : count == 1 ? .askAgain : .ask
        case .done: return .teaser
        default: return progress.step
        }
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

    /// The room goes as the keyboard comes, never at the tap before it: the
    /// messages went down behind the guide, then jumped up over the keyboard.
    /// `keyboardHasRoom` lasts until the keyboard is gone; `waited`: typing
    /// for a moment, and no keyboard came.
    static func room(typing: Bool, holdsDraft: Bool, keepsFocusAfterSend: Bool, keyboardHasRoom: Bool, waited: Bool) -> Room {
        if keyboardHasRoom { return .given }
        if typing { return keepsFocusAfterSend || waited ? .held : .shown }
        return holdsDraft ? .draft : .shown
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
    /// The bot a session's guide leads to: its chat takes up there.
    @ObservationIgnored var leadsTo: String?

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

    /// One of the bot's workstreams is on screen: going back into one the
    /// try started was the last thing to learn.
    func noteOpened(_ ref: String, of profile: String, on dashboardID: UUID?) {
        guard var kept = progress(with: profile, on: dashboardID), kept.isActive, !kept.known.contains(ref),
              kept.step == .askAgain || kept.step == .open else { return }
        kept.step = .done
        keep(kept)
    }
}
