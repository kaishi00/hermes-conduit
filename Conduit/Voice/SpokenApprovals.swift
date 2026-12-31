//
//  SpokenApprovals.swift
//  Conduit
//
//  Classic voice answers what waits on the user's OK out loud: a change
//  Hermes asked for on this iPhone (calendar, reminders, alarms), a
//  confirmation Hermes put on screen, or an approval in the open chat or a
//  voice job. A live call answers these with its own tools; Classic voice is
//  Hermes itself, which can't approve for the user, so Conduit takes a plain
//  yes or no when exactly one thing waits and answers it as a tap would,
//  which takes its card away. Hermes still hears the words.
//

import Foundation

/// What a spoken yes or no answers.
enum SpokenApprovalTarget: Equatable {
    /// A change Hermes asked for on this iPhone, by its id.
    case phoneChange(id: String)
    /// A confirmation Hermes put on screen, by its id.
    case presented(id: String)
    /// An approval card in the open chat, by its message id.
    case chatApproval(messageID: String)
    /// The approval a voice job's turn waits on.
    case jobApproval(id: UUID)
}

@MainActor
enum SpokenApprovals {
    /// A phone change only its card answers, never a spoken yes or no: a
    /// photo goes once the user sees it there, and a shortcut runs from its
    /// card's Run, where its input shows. Such a card still counts as
    /// waiting, so a yes with it waiting answers nothing else.
    static func answeredOnlyOnCard(_ kind: PhoneChange.Kind) -> Bool {
        kind == .sendPhoto || kind == .runShortcut
    }

    /// What waits on the user while they speak.
    struct Waiting {
        var phoneChanges: [String] = []
        /// The phone changes among them that cancel an alarm, where "cancel
        /// it" is a yes rather than a no.
        var cancellingAlarms: Set<String> = []
        /// The phone changes already waiting when the user last sent words
        /// (all of them, before they first do in this run). The reply now
        /// answered wasn't where Hermes asked for one, so a yes may mean
        /// something else, and these take a tap or a live call's question.
        var staleChanges: Set<String> = []
        /// The phone changes whose card hasn't shown yet which place they
        /// go off at: a no answers one, a yes doesn't.
        var waitingForPlace: Set<String> = []
        /// The phone change the user's last spoken words said yes to too
        /// soon, before its place showed: stale now, but a no right after
        /// still means it.
        var heldForPlace: Set<String> = []
        var presented: [PresentedConfirm] = []
        var chatApprovals: [String] = []
        var jobApprovals: [UUID] = []

        var count: Int { phoneChanges.count + presented.count + chatApprovals.count + jobApprovals.count }
    }

    /// The one thing `words` answer and whether they approve it. A phone
    /// change also takes a short phrase naming it ("delete it", "mark it
    /// done"), and a confirmation the phrases Hermes gave for it; an
    /// approval of a command takes a plain yes, since "run it" or "delete
    /// it" could as well be a new request about the command. Nil when
    /// they aren't a plain yes or no for it, when nothing or more than one
    /// thing waits (which one a bare yes meant would be a guess), or when
    /// the one is a phone change Hermes asked for before the user's last
    /// words.
    static func answer(_ words: String, waiting: Waiting) -> (target: SpokenApprovalTarget, approve: Bool)? {
        guard waiting.count == 1 else { return nil }
        // "No", "no thanks", "never mind": a no with nothing more. "No, make
        // it 5" is a change, which only Hermes can make.
        let heard = VoiceThreadRouting.heldRequestAnswer(words)
        var declines = heard == .no(change: nil)
        var ledByNo = false
        if case .no = heard { ledByNo = true }
        let target: SpokenApprovalTarget
        let approves: Bool
        // Cancelling an alarm: "cancel it" is the yes there.
        let cancelsAlarm = waiting.phoneChanges.first.map(waiting.cancellingAlarms.contains) ?? false
        if let id = waiting.phoneChanges.first {
            // Asked for before the reply now answered: which question the
            // words answer would be a guess, and a yes can delete.
            guard !waiting.staleChanges.contains(id) else {
                return declines && waiting.heldForPlace.contains(id) ? (.phoneChange(id: id), false) : nil
            }
            target = .phoneChange(id: id)
            // A yes, or a short "change it" / "delete it" naming the change.
            approves = !waiting.waitingForPlace.contains(id) && PhoneVoiceTools.confirmsChange(words, cancelsAlarm: cancelsAlarm)
        } else if let prompt = waiting.presented.first {
            // A Link's question is answered only on the panel: it still
            // counts as waiting, but no yes or no answers it.
            guard prompt.canConfirm else { return nil }
            target = .presented(id: prompt.id)
            // A yes, or one of the phrases Hermes gave ("send it"). A
            // Link's ask, which goes to another person's Hermes and isn't
            // said aloud here, takes only its phrase ("share it"), and so
            // does a room's work ask ("start it", "send it").
            approves = prompt.isConfirmed(by: words, bareYes: prompt.link == nil && prompt.room?.work != true)
            // The panel's own no, said aloud ("Don't start", "don't send it"),
            // declines rather than reading as a change.
            if !declines, prompt.room?.work == true { declines = Self.saysDont(prompt.actionLabel, in: words) }
        } else if let messageID = waiting.chatApprovals.first {
            target = .chatApproval(messageID: messageID)
            approves = VoiceCallDecisionOutcome.isYes(words)
        } else if let jobID = waiting.jobApprovals.first {
            target = .jobApproval(id: jobID)
            approves = VoiceCallDecisionOutcome.isYes(words)
        } else {
            return nil
        }
        // Words led by a no ("cancel it", "don't send it") never approve,
        // even when they repeat a phrase that would; only cancelling an
        // alarm takes "cancel it" as the yes.
        if ledByNo, !cancelsAlarm { return declines ? (target, false) : nil }
        if approves { return (target, true) }
        return declines ? (target, false) : nil
    }

    /// The one phone change `words` say yes to while its card hasn't shown
    /// its place yet, so the yes does nothing (`Waiting.heldForPlace`).
    static func heldForPlace(_ words: String, waiting: Waiting) -> Set<String> {
        guard waiting.count == 1, let id = waiting.phoneChanges.first, waiting.waitingForPlace.contains(id),
              !waiting.staleChanges.contains(id) || waiting.heldForPlace.contains(id),
              PhoneVoiceTools.confirmsChange(words) else { return [] }
        return [id]
    }

    /// "Don't start", "do not start it": the action's no, with nothing more.
    static func saysDont(_ action: String, in words: String) -> Bool {
        let said = words.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let verb = action.lowercased()
        guard !verb.isEmpty else { return false }
        for lead in [["don't"], ["dont"], ["do", "not"]] where said.starts(with: lead) {
            let rest = Array(said.dropFirst(lead.count))
            return rest == [verb] || rest == [verb, "it"]
        }
        return false
    }
}
