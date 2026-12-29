//
//  PulseFeed.swift
//  Conduit
//
//  The Pulse screen's data: the cards Pulse
//  brought the user, their ratings, and what the ratings taught it. The
//  plugin keeps all of it (pulse_learning.py) and serves it on
//  /api/plugins/conduit_push/pulse/feed, /rate and /learned. A rating
//  changes what Pulse does on the host: each kind sits on a loudness ladder
//  (push, Pulse screen, morning brief, off), and a thumbs down's reason adds
//  a lesson the user can undo. Before 0.81.1 thumbs moved a kind along the
//  ladder; from then (`pulse_learns`) thumbs, Do it and Done teach Pulse
//  what to bring up and how loudly, and a kind's level is the loudest it gets.
//  From 0.84.0 (`pulse_explains`) it shows what it learned: a card's Why?
//  names the biggest part learning played, What Pulse learned lists what
//  learning holds with Reset, and What Pulse left out lists what the reports
//  didn't bring up, with Bring it up. From 0.86.0 (`pulse_hours`) a thumbs
//  down's Wrong time puts the card away until a better time and keeps its
//  kind's notifications out of that part of the day, and Not now's later
//  today ends when the night starts. From 0.88.0 (`pulse_dates`) Pulse
//  brings up birthdays and anniversaries every year and looks two weeks
//  ahead once a day, and What Pulse left out names the look ahead for what
//  it left out. From 0.90.0 (`pulse_inbox`) Pulse memory keeps deadlines
//  from the Shortcuts inbox: a deadline's card can be done, and Do it
//  starts a new chat, as it came from none. From 0.96.0 (`pulse_look`)
//  Pulse's turns look things up before they write, and a card's Why? says
//  what its turn looked at. From 0.98.0 (`pulse_proposals`) an event or
//  reminder a turn would add is a suggestion on a card of its own, with Add
//  and Not now: the phone that tapped Add applies it without its own card.
//  From 0.106.0 (`pulse_next`) a report can bring up a next step, after
//  something got done or an event ended, with a level of its own in What
//  Pulse learned. From 0.107.0 a card whose Do it stalled comes back once,
//  and its Why? says when Do it was tapped. From 0.117.1 a card from a
//  Kanban task's worker names the task: it links the task, and Do it
//  starts a new chat. From 0.150.0 (`pulse_looks`) a card carries the pick
//  it was made from (PulseLook): the app draws its shape and its actions,
//  Ask leaves its words in the chat's composer, and the morning brief comes
//  in parts. An update to the thing a card follows rewrites that card.
//

import Foundation

/// One thing Pulse brought the user: a follow-up on what Hermes promised,
/// a report on what it saw in the chats, or the morning brief.
struct PulseCard: Equatable, Identifiable {
    let id: Int
    /// "followup", "noticed" (one of a report's items), "report" or "brief".
    let kind: String
    /// The loudness it went out at: "push", "screen" or "brief".
    let level: String
    /// What Hermes promised, in Pulse's words.
    let title: String
    /// Hermes' own words in the chat.
    let quote: String
    let news: String
    /// Why Pulse spoke up.
    let why: String
    let profile: String
    let chatID: String
    let chatTitle: String
    /// The Kanban task whose worker's session its chat is (0.117.1): Hermes
    /// won't reopen that as a chat, so the card shows the task instead and
    /// Do it starts a new chat. "" for a worker whose task wasn't named,
    /// nil for a card from a chat or from no chat.
    let kanbanTask: String?
    /// Why Do it goes past the card's chat by default (notifier 0.228.0,
    /// issue 3827): "gateway" for a messaging platform's chat, "idle" for
    /// one quiet for three days, "cron" for a scheduled job's run; nil when
    /// Do it opens it.
    let doItElsewhere: String?
    /// Its chat is a scheduled job's run, where Hermes refuses messages
    /// (issue 5522): Do it never opens it, picked or not.
    var isFromScheduledRun: Bool { doItElsewhere == "cron" }
    /// Where Do it went the last time it got a card of this kind done
    /// (notifier 0.235.0, "do_it_like"): Do it goes there first, ahead of
    /// Settings > Pulse's pick (Eric, 2026-12-05); nil with no such Do it.
    let doItLike: PulseDoItLike?
    /// Hermes' `messages.id` of the promise in its chat.
    let messageID: Int?
    let createdAt: Date?
    let seenAt: Date?
    let briefedAt: Date?
    /// The promise or to-do a follow-up is about (memory's item).
    let itemID: Int?
    /// What a report item is about ("date", "promise"…) on a "noticed" card.
    let topic: String
    /// Why it came back after a Do it that stalled (0.107.0): "unsent" (nothing
    /// was sent from the chat) or "not_done" (Pulse's checks found it not
    /// done); "" for a card that never came back.
    let back: String
    /// When that Do it was tapped.
    let backActedAt: Date?
    /// When Do it was last tapped on it (0.222.6), nil for never: the card
    /// stays up, in progress, until it's done, put away or back (notifier
    /// issue 1234).
    var actedAt: Date?
    /// The morning brief it went out in (0.68.0): the brief's own card and
    /// the held cards it brought share it, and show together.
    let brief: String
    /// Swiped away ("Not now"), or put away by Wrong time on a thumbs down
    /// (0.86.0): in Done and cleared.
    var dismissedAt: Date?
    /// Not now until a time (30 minutes, later today, tomorrow, next week), or Wrong
    /// time until a better one (0.86.0): when it comes back as new
    /// (0.78.3), nil for one swiped away for good.
    var restUntil: Date?
    /// When it was marked done: by the user on the Pulse screen, or by
    /// Pulse once a chat showed it got done, after Do it or (0.87.0)
    /// wherever it was done.
    var doneAt: Date?
    /// "user" or "pulse"; "moved" or "calendar" for one Pulse put away
    /// following the calendar, which sets `doneAt` too but isn't done
    /// (`isPutAwayByCalendar`, notifier issue 1334).
    var doneBy: String
    /// "up", "down" or "".
    var rating: String
    var reason: String
    var ratedAt: Date?
    /// Hermes' reply as it wrote it (a report, a brief): bold, links and
    /// lines kept. Parsed once, not on every redraw.
    let formattedNews: AttributedString
    /// The biggest part what Pulse learned played in bringing it up, for
    /// its Why? (0.84.0); nil when learning added next to nothing.
    let learned: PulsePreference?
    /// What the turn that brought it up looked at first, by source
    /// (pulse_tools labels: "calendar", "phone", "contacts", "maps", "web";
    /// 0.96.0; "location", 0.100.0), for its Why?. Never the queries.
    let looked: [String]
    /// A suggestion's (kind "proposal", 0.98.0): what Add puts on the phone,
    /// and where it stands.
    var proposal: PulseProposal?
    /// What it shows besides its words, and its actions (0.150.0); nil from
    /// an older plugin, or for a card made before picks.
    let look: PulseLook?
    /// What it's about, as Pulse keys it ("item:41", "job:default:3"), and
    /// when Pulse last rewrote it because that thing changed (0.150.0).
    let subject: String
    let updatedAt: Date?
    let background: PulseBackground?

    init?(json: Any) {
        guard let object = json as? [String: Any], let id = PulseJSON.int(object["id"]) else { return nil }
        self.id = id
        kind = object["kind"] as? String ?? ""
        level = object["level"] as? String ?? ""
        title = object["title"] as? String ?? ""
        quote = object["quote"] as? String ?? ""
        news = object["news"] as? String ?? ""
        why = object["why"] as? String ?? ""
        profile = object["profile"] as? String ?? ""
        background = PulseBackground(json: object["background"])
        chatID = object["chat_id"] as? String ?? ""
        chatTitle = object["chat_title"] as? String ?? ""
        kanbanTask = object["kanban_task"] as? String
        doItElsewhere = (object["do_it_elsewhere"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        doItLike = PulseDoItLike(json: object["do_it_like"])
        messageID = PulseJSON.int(object["message_id"])
        createdAt = PulseJSON.date(object["created_at"])
        seenAt = PulseJSON.date(object["seen_at"])
        briefedAt = PulseJSON.date(object["briefed_at"])
        itemID = PulseJSON.int(object["item_id"])
        topic = object["topic"] as? String ?? ""
        back = object["back"] as? String ?? ""
        backActedAt = PulseJSON.date(object["back_acted_at"])
        actedAt = PulseJSON.date(object["acted_at"])
        brief = object["brief"] as? String ?? ""
        dismissedAt = PulseJSON.date(object["dismissed_at"])
        restUntil = PulseJSON.date(object["rest_until"])
        doneAt = PulseJSON.date(object["done_at"])
        doneBy = object["done_by"] as? String ?? ""
        rating = object["rating"] as? String ?? ""
        reason = object["reason"] as? String ?? ""
        ratedAt = PulseJSON.date(object["rated_at"])
        formattedNews = Self.formatted(news, markdown: kind != "followup")
        learned = PulsePreference(json: object["learned"], chatPlace: PulsePreference.chatPlace(profile, chatID),
                                  chatTitle: chatTitle)
        looked = PulseJSON.strings(object["looked"])
        proposal = PulseProposal(json: object["proposal"])
        look = PulseLook(json: object["look"])
        subject = object["subject"] as? String ?? ""
        updatedAt = PulseJSON.date(object["updated_at"])
    }

    /// Rewritten since it was made: a job failed again, a step moved on.
    var wasUpdated: Bool {
        guard let updatedAt, let createdAt else { return false }
        return updatedAt.timeIntervalSince(createdAt) >= 1
    }

    /// Held for the morning brief and not in one yet.
    var isHeld: Bool { level == PulseLevel.brief.rawValue && briefedAt == nil }

    /// Put away by Wrong time, not by Not now: the plugin rates it and puts
    /// it away at the same moment, and a rating stays when the card is put
    /// back and swiped away again.
    var isAwayForWrongTime: Bool {
        guard let dismissedAt, let ratedAt, reason == PulseDownReason.wrongTime.rawValue else { return false }
        return abs(dismissedAt.timeIntervalSince(ratedAt)) < 1
    }

    /// One of a report's items, on its own card.
    var isNoticed: Bool { kind == "noticed" }

    /// A report item Pulse found on its own, in a chat it didn't remember,
    /// the calendar, reminders or the Shortcuts inbox: nothing remembered
    /// is behind it.
    var isFound: Bool { isNoticed && itemID == nil }

    /// A suggestion Pulse made instead of changing the phone (0.98.0).
    var isProposal: Bool { kind == PulseProposal.kind }

    /// Done or swiped away, or a suggestion that's settled (added, or not):
    /// it goes under Done and cleared.
    var isCleared: Bool {
        doneAt != nil || dismissedAt != nil || (isProposal && proposal?.isOpen != true)
    }

    /// Do it was tapped and it isn't done or put away yet: it stays on the
    /// screen, dimmed and marked In progress (notifier issue 1234).
    /// A card back after a Do it that stalled is new again from when it came
    /// back (`createdAt`), so only a tap since then counts: Do it again
    /// starts over.
    var isInProgress: Bool {
        guard let actedAt, !isCleared else { return false }
        return createdAt.map { actedAt >= $0 } ?? true
    }

    /// The card as shown, with a Do it tapped here (`tapped`) the feed may
    /// not have yet: the later of the two taps, but never one from before
    /// the card came back as new.
    func withTapHere(_ tapped: Date?) -> PulseCard {
        guard let tapped, createdAt.map({ tapped >= $0 }) ?? true else { return self }
        if let actedAt, actedAt >= tapped { return self }
        var card = self
        card.actedAt = tapped
        return card
    }

    /// "In progress · Do it 5 min. ago", for an in-progress card.
    func inProgressText(now: Date = Date()) -> String? {
        guard isInProgress, let actedAt else { return nil }
        let when = PulseLook.relativeString(for: actedAt, relativeTo: now)
        return AppLocalization.string("In progress · Do it \(when)", table: .pulse)
    }

    /// Put away by Not now or Wrong time, and not done meanwhile. One Pulse
    /// marks done while it rests (0.87.0) doesn't come back at its time, so
    /// it shows as done, and Undo leaves it put away.
    var isResting: Bool { dismissedAt != nil && doneAt == nil }

    /// Pulse put it away following the calendar: its day or time changed, or
    /// its calendar entry is cancelled or gone (notifier issue 1334).
    var isPutAwayByCalendar: Bool { !isResting && (doneBy == "moved" || doneBy == "calendar") }

    /// A cleared card's label: what put it away and when it comes back, or,
    /// done (while it rested too), who saw it done.
    var clearedTitle: String {
        guard isResting else {
            switch doneBy {
            case "pulse": return AppLocalization.string("Done, seen in the chat", table: .pulse)
            // Put away by Pulse following the calendar (notifier issue 1334):
            // what the card said about a day stopped being true. Not done.
            case "moved": return AppLocalization.string("The day changed", table: .pulse)
            case "calendar": return AppLocalization.string("No longer on the calendar", table: .pulse)
            default: return AppLocalization.string("Done")
            }
        }
        let away = isAwayForWrongTime ? PulseDownReason.wrongTime.title : AppLocalization.string("Not now")
        guard let restUntil else { return away }
        return away + " · " + PulseRest.backText(restUntil)
    }

    /// What Undo of Done does, for VoiceOver: a card put away stays away;
    /// one about something Pulse remembers has that thing checked on again;
    /// any other is back on the list.
    var undoDoneHint: String {
        if dismissedAt != nil { return AppLocalization.string("Keeps the card put away", table: .pulse) }
        return itemID != nil ? AppLocalization.string("Pulse checks on it again", table: .pulse)
            : AppLocalization.string("Puts the card back on the list", table: .pulse)
    }

    /// Follow-ups and report items take ratings; a whole report or a brief
    /// is Hermes' own reply.
    var isRatable: Bool { kind == "followup" || isNoticed }

    /// A follow-up, or a report item drawn from something Pulse remembers,
    /// can be marked done: that thing closes, without a rating. One Pulse
    /// found on its own can be too, by a plugin that takes it
    /// (AppState.canMarkPulseCardDone).
    var canBeDone: Bool { (kind == "followup" || isNoticed) && itemID != nil }

    /// It can be acted on in the chat the remembered thing came from, or in
    /// a new one for a deadline from the Shortcuts inbox (0.90.0), which
    /// came from no chat, or for one from a Kanban task's worker (0.117.1).
    var isActionable: Bool {
        (kind == "followup" || (isNoticed && itemID != nil))
            && (!chatID.isEmpty || topic == "deadline" || kanbanTask != nil)
            && hasReminder
    }

    /// Do it has a reminder to leave in the composer.
    var hasReminder: Bool { !(news.isEmpty && title.isEmpty) }

    /// The card's heading: a report item's topic, else its kind.
    var heading: String { isNoticed ? PulseCardKind.topic(topic) : PulseCardKind.title(kind) }

    /// Why a card came back after a Do it that stalled, in the app's
    /// language, for its Why? in place of the plugin's English (0.107.0);
    /// nil for one that never came back, or a reason this build doesn't know.
    func backText(now: Date = Date()) -> String? {
        guard let backActedAt else { return nil }
        let when = PulseLook.relativeString(for: backActedAt, relativeTo: now)
        switch back {
        case "unsent": return AppLocalization.string("You tapped Do it \(when) but didn't send it.", table: .pulse)
        case "not_done": return AppLocalization.string("You tapped Do it \(when), and it isn't done yet.", table: .pulse)
        default: return nil
        }
    }

    /// What the turn that brought it up looked at first, as its Why? says
    /// it (0.96.0); nil when it looked at nothing.
    var lookedText: String? {
        let names = looked.compactMap(PulseCardKind.lookedSource)
        guard !names.isEmpty else { return nil }
        let list = names.formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
        return AppLocalization.string("Before writing this, Pulse looked at \(list).", table: .pulse)
    }

    /// What Do it leaves in that chat's composer: the reminder, and an ask
    /// that fits what the card is about, for the user to send or change.
    /// Something the user meant to do gets taken care of; what Hermes said
    /// it would do (a follow-up, a promise) gets a go-ahead; a date ahead,
    /// getting ready; a deadline, taking care of it before then; a next
    /// step (0.106.0), taking care of it like a plan; something
    /// watched, where it stands; an interest, more about it; anything else,
    /// a look. A look showing something wrong (``showsProblem``) asks to find
    /// out what's wrong and fix it, whatever the topic (issue 2082).
    /// One from a Kanban task's worker asks Hermes to get the task going
    /// again: the work happens on the board, not in a chat.
    var actionMessage: String {
        let reminder = news.isEmpty ? title : news
        if let kanbanTask {
            return kanbanTask.isEmpty
                ? AppLocalization.string("Pulse reminded me: \(reminder)\n\nIt came up in the work on a Kanban task. Find the task on the board, and if it's stuck, get it going again.", table: .pulse)
                : AppLocalization.string("Pulse reminded me: \(reminder)\n\nIt came up in the work on Kanban task \(kanbanTask). Check the task on the board, and if it's stuck, get it going again.", table: .pulse)
        }
        // Something that went wrong asks for a fix, not another status
        // question (issue 2082): its look shows a status that isn't OK or a
        // job whose latest run failed.
        if showsProblem {
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nFind out what's wrong and fix it.", table: .pulse)
        }
        switch kind == "followup" ? "promise" : topic {
        case "promise":
            return AppLocalization.string("Pulse reminded me: \(reminder)\n\nGo ahead with it now.", table: .pulse)
        case "commitment", "reminder", "intention", "follow-up", "next":
            return AppLocalization.string("Pulse reminded me: \(reminder)\n\nLet's take care of it now.", table: .pulse)
        case "date":
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nHelp me get ready for it.", table: .pulse)
        case "deadline":
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nHelp me take care of it before then.", table: .pulse)
        case "watch":
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nWhere does that stand now?", table: .pulse)
        case "interest":
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nTell me more.", table: .pulse)
        default:
            return AppLocalization.string("Pulse brought this up: \(reminder)\n\nLet's look into it.", table: .pulse)
        }
    }

    /// Where the card came from, for Do it's message in another chat: the
    /// chat's title and its session id (`profile/id` for a named profile,
    /// as Hermes' session search takes it), so Hermes can look there for more.
    var cameFromLine: String {
        let session = profile.isEmpty ? chatID : "\(profile)/\(chatID)"
        return chatTitle.isEmpty
            ? AppLocalization.string("This came up in another chat of mine (session \(session)). Look there if you need more of what was said.", table: .pulse)
            : AppLocalization.string("This came up in my chat “\(chatTitle)” (session \(session)). Look there if you need more of what was said.", table: .pulse)
    }

    /// Whether the card's look shows something wrong: a warning or failing
    /// status, or a job whose latest run failed.
    var showsProblem: Bool {
        switch look?.body {
        case let .status(_, state): state != .ok
        case let .runs(_, results): results.last == false
        default: false
        }
    }

    static func formatted(_ news: String, markdown: Bool) -> AttributedString {
        guard markdown else { return AttributedString(news) }
        // The feed is read every minute while Pulse shows, mostly the same
        // cards: each card's news is parsed once, not on every read
        // (issue 1728).
        let key = news as NSString
        if let cached = formattedNewsCache.object(forKey: key) { return cached.value }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let value = (try? AttributedString(markdown: MarkdownTildes.escapingLone(news), options: options)) ?? AttributedString(news)
        formattedNewsCache.setObject(FormattedNews(value), forKey: key, cost: news.utf8.count)
        return value
    }

    private final class FormattedNews {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let formattedNewsCache: NSCache<NSString, FormattedNews> = {
        let cache = NSCache<NSString, FormattedNews>()
        cache.countLimit = 256
        cache.totalCostLimit = 1024 * 1024
        return cache
    }()
}

/// A suggestion Pulse made instead of changing the phone (0.98.0,
/// `pulse_proposals`): an event or reminder its turn would have added, kept
/// for the user's Add. Its card follows the phone change Add asked for.
struct PulseProposal: Equatable {
    /// A suggestion card's kind.
    static let kind = "proposal"

    enum State: String {
        /// Waiting for Add or Not now.
        case waiting
        /// Add asked the phone for it, and the phone hasn't said yet.
        case adding
        case added
        /// Added, then changed on the phone.
        case changed
        /// The phone couldn't add it (`note` says why).
        case failed
        /// Not now, or the phone's own card said no.
        case notAdded = "not_added"
        /// Its time passed before Add, or its turn ended without its message.
        case expired
        /// Undo asked the phone to take it off.
        case removing
        case removed
    }

    let id: Int
    /// "add_event" or "add_reminder".
    let kind: String
    /// What it adds and where, written by the plugin from the change itself
    /// ("Add to Personal: Dinner at Nopa, Sat 25 Oct, 19:00 to 21:00").
    let line: String
    var state: State
    /// The phone's reason, when it couldn't add it or changed it.
    var note: String
    let expiresAt: Date?
    /// The phone change Add asked for, and Undo's: the phone that tapped
    /// applies it without its own card (AppState.applyPulseApproval).
    var changeID: String?
    var undoID: String?

    /// Nil for a state this app doesn't know: the card shows no buttons.
    init?(json: Any?) {
        guard let object = json as? [String: Any], let id = PulseJSON.int(object["id"]),
              let state = (object["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
        self.id = id
        self.state = state
        kind = object["kind"] as? String ?? ""
        line = object["line"] as? String ?? ""
        note = object["note"] as? String ?? ""
        expiresAt = PulseJSON.date(object["expires_at"])
        changeID = (object["change_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        undoID = (object["undo_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    var isEvent: Bool { kind == "add_event" }

    /// The phone change Add (or Undo) asks for, as the card shows it: the
    /// phone applies only a change of this kind without its own card.
    func phoneChangeKind(undo: Bool) -> PhoneChange.Kind {
        if undo { return isEvent ? .deleteEvent : .deleteReminder }
        return isEvent ? .addEvent : .addReminder
    }

    /// Still to settle: waiting for Add, or on its way to the phone.
    var isOpen: Bool { state == .waiting || state == .adding }

    /// Undo takes it off the phone again.
    var canUndo: Bool { state == .added || state == .changed }

    /// On its way to or off the phone.
    var isInFlight: Bool { state == .adding || state == .removing }

    /// Where it stands, as its card says it once Add was tapped (or it
    /// settled without it).
    var stateText: String {
        switch state {
        case .waiting: return ""
        case .adding: return AppLocalization.string("Adding…", table: .pulse)
        case .added:
            return isEvent ? AppLocalization.string("Added to your calendar", table: .pulse)
                : AppLocalization.string("Added to your reminders", table: .pulse)
        case .changed: return AppLocalization.string("Added, then changed on your phone", table: .pulse)
        case .failed: return AppLocalization.string("Couldn't add it", table: .pulse)
        case .notAdded: return AppLocalization.string("Not added", table: .pulse)
        case .expired: return AppLocalization.string("Expired", table: .pulse)
        case .removing: return AppLocalization.string("Removing…")
        case .removed:
            return isEvent ? AppLocalization.string("Removed from your calendar", table: .pulse)
                : AppLocalization.string("Removed from your reminders", table: .pulse)
        }
    }
}

/// The Pulse screen's order: the newest morning brief with the cards it
/// brought (or its summary alone), then what's still open, then what's done
/// or swiped away.
struct PulseLayout: Equatable {
    struct Brief: Equatable, Identifiable {
        let card: PulseCard
        /// The held cards it brought, oldest first.
        let items: [PulseCard]

        var id: Int { card.id }
        /// Brought no held cards (0.76.0): the brief is its summary alone.
        var isSummary: Bool { items.isEmpty }
        var left: Int { items.filter { !$0.isCleared }.count }
        /// Every card it brought is done or swiped away.
        var isHandled: Bool { left == 0 }

        /// Its cards still open, by id, each with when it came, which a
        /// fold notes.
        var openCards: [Int: Double] {
            let open = items.filter { !$0.isCleared }.map { ($0.id, ($0.createdAt ?? .distantPast).timeIntervalSince1970) }
            return Dictionary(open, uniquingKeysWith: { first, _ in first })
        }

        /// Shown as one row: folded from its header (`folded`, its
        /// `openCards` then) until it's opened again, or with every card it
        /// brought handled, unless `opened` on this visit. Not once a card in
        /// it is open that wasn't then, or has come again since: one back
        /// from Not now or Wrong time (the host makes it new again), or put
        /// back with Undo.
        /// Nor while `focused`, the card a Pulse mark or Bring it up opened
        /// (a push opens the screen at its top), is it or one of its cards.
        func isFolded(folded: [Int: Double]?, opened: Bool, focused: Int?) -> Bool {
            if let focused, focused == id || items.contains(where: { $0.id == focused }) { return false }
            if let folded, openCards.allSatisfy({ card, at in folded[card].map { abs($0 - at) < 0.001 } ?? false }) {
                return true
            }
            return !isSummary && isHandled && !opened
        }
    }

    /// The newest brief, even when it's all handled (it folds to one row):
    /// each morning's replaces the one before. Also an older one a Pulse
    /// mark or Bring it up opened, at it or at one of its cards.
    var briefs: [Brief] = []
    /// What's still open, older briefs' open cards among it: each stays on
    /// the screen as a card of its own once a newer brief has come.
    var open: [PulseCard] = []
    /// Done or swiped away, newest first, with older briefs and what they
    /// brought that's handled.
    var cleared: [PulseCard] = []
    var clearedBriefs: [Brief] = []

    init() {}

    /// `keeping`: cards that stay where they are though cleared (the one a
    /// Pulse mark or Bring it up opened).
    init(cards: [PulseCard], keeping: Set<Int> = []) {
        var grouped: [String: [PulseCard]] = [:]
        // A suggestion is always a card of its own, with its Add and Undo:
        // the plugin puts one on the screen, never holds it for a brief.
        for card in cards where !card.brief.isEmpty && card.kind != "brief" && !card.isProposal {
            grouped[card.brief, default: []].append(card)
        }
        var taken: Set<Int> = []
        var newest = true
        for card in cards where card.kind == "brief" && !card.brief.isEmpty {
            var items = (grouped[card.brief] ?? []).sorted { ($0.createdAt ?? .distantPast, $0.id) < ($1.createdAt ?? .distantPast, $1.id) }
            taken.insert(card.id)
            // One a Pulse mark or Bring it up opened, at it or at one of its
            // cards (the screen keeps the card's id), stays whole while it's kept.
            if newest || keeping.contains(card.id) || items.contains(where: { keeping.contains($0.id) }) {
                briefs.append(Brief(card: card, items: items))
            } else {
                // A newer brief came: this one goes to Done with what it
                // brought that's handled, and the rest stay as cards of their own.
                items = items.filter(\.isCleared)
                clearedBriefs.append(Brief(card: card, items: items))
            }
            taken.formUnion(items.map(\.id))
            newest = false
        }
        for card in cards where !taken.contains(card.id) {
            if card.isCleared && !keeping.contains(card.id) { cleared.append(card) } else { open.append(card) }
        }
    }

    /// The brief that brought `card`, with cards left or all handled.
    func brief(bringing card: Int) -> Brief? {
        (briefs + clearedBriefs).first { brief in brief.items.contains { $0.id == card } }
    }

    /// A brief that brought nothing counts as one.
    var clearedCount: Int { cleared.count + clearedBriefs.reduce(0) { $0 + max(1, $1.items.count) } }

    /// Nothing left on the screen: no open card, no brief with cards left,
    /// and no brief that is its summary alone (it lists what's still open).
    var isCaughtUp: Bool { open.isEmpty && briefs.allSatisfy { $0.isHandled && !$0.isSummary } }
}

/// A filter on the Pulse screen (desktop issue 1060): the cards under one
/// heading, with a status card in trouble under Warning or Failing apart
/// from its heading's. A brief counts once, as Morning brief: the cards it
/// brought show in its block.
struct PulseFilter: Equatable, Identifiable {
    let key: String
    let title: String
    var count: Int
    /// A status card's state, drawn in its colour.
    let tone: PulseLook.State?

    var id: String { key }

    /// The filter a card falls under.
    static func of(_ card: PulseCard) -> PulseFilter {
        if !card.isProposal, case .status(_, let state)? = card.look?.body, state != .ok {
            let title = state == .warn ? AppLocalization.string("Warning") : AppLocalization.string("Failing", table: .pulse)
            return PulseFilter(key: "status:\(state.rawValue)", title: title, count: 1, tone: state)
        }
        // Keyed by kind and topic, not the words, which change with the language.
        return PulseFilter(key: card.isNoticed ? "topic:\(card.topic)" : "kind:\(card.kind)", title: card.heading, count: 1, tone: nil)
    }

    /// The filters for what's up, in the order their first card comes (the
    /// briefs first, as they show), each with its count; none while
    /// everything shares one.
    static func filters(_ layout: PulseLayout) -> [PulseFilter] {
        var found: [PulseFilter] = []
        for card in layout.briefs.map(\.card) + layout.open {
            let filter = of(card)
            if let at = found.firstIndex(where: { $0.key == filter.key }) {
                found[at].count += 1
            } else {
                found.append(filter)
            }
        }
        return found.count > 1 ? found : []
    }
}

/// Where each card goes in Pulse's columns on a wide window (desktop issue
/// 1060): in their order, each into the shortest column so far (the left one
/// on a tie), so the newest stay at the top and no column runs long.
enum PulseColumns {
    /// The width from which the screen lays its cards across the window.
    static let minWidth: CGFloat = 900

    static func pack(_ heights: [CGFloat], count: Int, spacing: CGFloat) -> [Int] {
        var used = Array(repeating: CGFloat(0), count: max(1, count))
        return heights.map { height in
            var at = 0
            for column in used.indices.dropFirst() where used[column] < used[at] - 0.5 { at = column }
            used[at] += height + spacing
            return at
        }
    }
}

/// A kind's loudness on the ladder, loudest first.
enum PulseLevel: String, CaseIterable, Identifiable {
    case push, screen, brief, off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .push: return AppLocalization.string("Right away, with a notification", table: .pulse)
        case .screen: return AppLocalization.string("In Pulse, no notification", table: .pulse)
        case .brief: return AppLocalization.string("In the morning brief", table: .pulse)
        case .off: return AppLocalization.string("Off")
        }
    }
}

/// Why a thumbs down: each one changes something different on the host.
enum PulseDownReason: String, CaseIterable, Identifiable {
    case notRelevant = "not_relevant"
    case alreadyKnew = "already_knew"
    case tooLate = "too_late"
    case tooOften = "too_often"
    /// It came at a bad time, which says nothing about whether it was
    /// worth bringing up (0.86.0): it comes back at a better time, and a
    /// card that came with a notification keeps its kind's notifications
    /// out of that part of the day.
    case wrongTime = "wrong_time"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .notRelevant: return AppLocalization.string("Not relevant", table: .pulse)
        case .alreadyKnew: return AppLocalization.string("I already knew", table: .pulse)
        case .tooLate: return AppLocalization.string("Too late", table: .pulse)
        case .tooOften: return AppLocalization.string("Too often", table: .pulse)
        case .wrongTime: return AppLocalization.string("Wrong time", table: .pulse)
        }
    }

    /// The reasons the plugin acts on: Wrong time from 0.86.0.
    static func offered(knowsHours: Bool) -> [PulseDownReason] {
        knowsHours ? allCases : allCases.filter { $0 != .wrongTime }
    }
}

/// The kinds Pulse brings, as headings.
enum PulseCardKind {
    static func title(_ kind: String) -> String {
        switch kind {
        case "followup": return AppLocalization.string("Follow-ups")
        case "report": return AppLocalization.string("Reports", table: .pulse)
        case "brief": return AppLocalization.string("Morning brief")
        case "noticed": return AppLocalization.string("Noticed")
        case PulseProposal.kind: return AppLocalization.string("Suggestion", table: .pulse)
        default: return kind
        }
    }

    /// What a Pulse turn looked at (pulse_tools labels, 0.96.0), as Why?
    /// names it; nil for a source this app doesn't know.
    static func lookedSource(_ label: String) -> String? {
        switch label {
        case "calendar": return AppLocalization.string("your calendar", table: .pulse)
        case "phone": return AppLocalization.string("your phone", table: .pulse)
        case "contacts": return AppLocalization.string("your contacts", table: .pulse)
        case "maps": return AppLocalization.string("Maps")
        case "web": return AppLocalization.string("the web", table: .pulse)
        case "location": return AppLocalization.string("where you are", table: .pulse)
        default: return nil
        }
    }

    /// A report item's topic (pulse_report.KINDS on the host).
    static func topic(_ topic: String) -> String {
        switch topic {
        case "commitment": return AppLocalization.string("Commitment")
        case "promise": return AppLocalization.string("Promise")
        case "date": return AppLocalization.string("Date")
        case "follow-up": return AppLocalization.string("Follow-up")
        case "reminder": return AppLocalization.string("Reminder")
        case "watch": return AppLocalization.string("Watching")
        case "intention": return AppLocalization.string("Plan")
        case "interest": return AppLocalization.string("Interest")
        case "fact": return AppLocalization.string("Worth knowing")
        case "deadline": return AppLocalization.string("Deadline")
        case "next": return AppLocalization.string("Next step")
        case "prep": return AppLocalization.string("Getting ready")
        default: return AppLocalization.string("Noticed")
        }
    }

    /// What a lesson is about: a card kind's heading, else a report item's
    /// topic, which a report card's reasons teach about (0.81.1).
    static func name(_ kind: String) -> String {
        switch kind {
        case "followup", "report", "brief", "noticed": return title(kind)
        case "deadline": return AppLocalization.string("Deadlines", table: .pulse)
        case "next": return AppLocalization.string("Next steps", table: .pulse)
        default: return topic(kind)
        }
    }
}

/// A source Pulse lost sight of (pulse_access.py): the phone's calendar and
/// reminders, or where the user is, shared but not synced for two days.
struct PulseLostAccess: Equatable, Identifiable {
    enum Source: String {
        case phone, location
    }

    let source: Source
    /// The device that stopped syncing, as the plugin knows it.
    let device: String
    let since: Date

    var id: String { "\(source.rawValue):\(device)" }

    init?(json: Any) {
        guard let object = json as? [String: Any],
              let source = (object["source"] as? String).flatMap(Source.init(rawValue:)),
              let since = PulseJSON.date(object["since"]) else { return nil }
        self.source = source
        device = (object["device"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.since = since
    }

    /// The banner's words.
    var line: String {
        let device = device.isEmpty ? AppLocalization.string("your phone", table: .pulse) : device
        let day = since.formatted(.dateTime.weekday(.abbreviated).day().month().locale(AppLocalization.formattingLocale))
        switch source {
        case .phone:
            return AppLocalization.string("Pulse hasn't had an update from \(device) since \(day), so it may have missed changes to your calendar or reminders. Opening Conduit there catches it up.", table: .pulse)
        case .location:
            return AppLocalization.string("Pulse hasn't heard where you are from \(device) since \(day). Opening Conduit there catches it up.", table: .pulse)
        }
    }
}

/// Something a rating taught Pulse, which the user can undo.
struct PulseLesson: Equatable, Identifiable {
    let id: Int
    let kind: String
    /// "level", "rule", "sooner", "seen", "reset" (whose kind is the
    /// scope it forgot, 0.84.0) or "part" (no notifications in a part of
    /// the day, 0.86.0).
    let what: String
    /// The level, a rule's topic, what a reset forgot, or the part of the
    /// day: "morning", "midday", "evening" or "night".
    let value: String
    /// Why it was learned ("2 thumbs down", "too often", "set").
    let cause: String
    let createdAt: Date?
    /// A reset of what was learned about a chat: the chat's title (0.84.0).
    let chatTitle: String

    init?(json: Any) {
        guard let object = json as? [String: Any], let id = PulseJSON.int(object["id"]),
              let what = object["what"] as? String else { return nil }
        self.id = id
        self.what = what
        kind = object["kind"] as? String ?? ""
        value = object["value"] as? String ?? ""
        cause = object["cause"] as? String ?? ""
        createdAt = PulseJSON.date(object["created_at"])
        chatTitle = object["chat_title"] as? String ?? ""
    }

    /// The lesson in a line, in the app's language.
    var text: String {
        switch what {
        case "level":
            let level = PulseLevel(rawValue: value)?.title ?? value
            return AppLocalization.string("\(PulseCardKind.name(kind)): \(level)")
        case "rule":
            return AppLocalization.string("No updates about “\(value)”", table: .pulse)
        case "sooner":
            return kind == "followup" ? AppLocalization.string("Check on promises sooner", table: .pulse)
                : AppLocalization.string("\(PulseCardKind.name(kind)): Bring up sooner", table: .pulse)
        case "seen":
            return kind == "followup" ? AppLocalization.string("Skip news you already saw in the chat", table: .pulse)
                : AppLocalization.string("\(PulseCardKind.name(kind)): Skip what you already know", table: .pulse)
        case "reset":
            // A reset is about what learning held (its kind is the scope), or everything.
            return kind == "everything" ? AppLocalization.string("Forgot everything learned before this", table: .pulse)
                : AppLocalization.string("Reset: \(PulsePreference.subject(scope: kind, value: value, chatTitle: chatTitle))", table: .pulse)
        case "part":
            let name = PulseCardKind.name(kind)
            switch value {
            case "morning": return AppLocalization.string("\(name): No notifications in the morning", table: .pulse)
            case "midday": return AppLocalization.string("\(name): No notifications in the middle of the day", table: .pulse)
            case "evening": return AppLocalization.string("\(name): No notifications in the evening", table: .pulse)
            case "night": return AppLocalization.string("\(name): No notifications at night", table: .pulse)
            default: return AppLocalization.string("\(name): No notifications at that time of day", table: .pulse)
            }
        default:
            return what
        }
    }

    /// Why it was learned, in the app's language; nil when set by hand.
    var causeText: String? {
        switch cause {
        case "", "set", "reset": return nil
        case "too often": return AppLocalization.string("You said too often", table: .pulse)
        case "too late": return AppLocalization.string("You said too late", table: .pulse)
        case "already knew": return AppLocalization.string("You said you already knew", table: .pulse)
        case "not relevant": return AppLocalization.string("You said not relevant", table: .pulse)
        case "wrong time": return AppLocalization.string("You said wrong time", table: .pulse)
        default:
            return cause.hasSuffix("thumbs up") ? AppLocalization.string("After thumbs up", table: .pulse)
                : cause.hasSuffix("thumbs down") ? AppLocalization.string("After thumbs down", table: .pulse) : cause
        }
    }
}

/// GET /pulse/feed.
struct PulseFeedPage: Equatable {
    var cards: [PulseCard] = []
    var unseen = 0
    /// How many cards are urgent, due today or overdue (notifier issue
    /// 2086), for the app icon's number; nil from an older plugin.
    var due: Int?
    var levels: [String: PulseLevel] = [:]
    /// Pulse's own chat, behind the screen (0.56.0); nil from an older
    /// plugin, or before the chat is made.
    var homeChatID: String?
    /// The profile Pulse runs in, where its chat is (0.126.2); nil from an
    /// older plugin, whose Pulse runs in the dashboard's default profile.
    var profile: String?
    /// Why Pulse is quiet now, and when it speaks up again (0.80.2); nil
    /// while it isn't, and from an older plugin.
    var quietNow: PulseQuietReason?
    var quietEndsAt: Date?
    /// Pulse's turns failing in a row, in the plugin's own words (English,
    /// 0.225.0): how many and since when; nil while they get through, and
    /// from an older plugin.
    var trouble: String?
    /// What Pulse lost sight of (0.293.0, pulse_access): a source shared
    /// with it that stopped syncing; empty while none, and from an older plugin.
    var lostAccess: [PulseLostAccess] = []
    /// The night (0.86.0), for Not now's choices; nil when there's none,
    /// and from an older plugin.
    var night: PulseNight?
    /// The morning brief's time in minutes into the day (0.86.0), for Not
    /// now's choices at night; nil from an older plugin.
    var briefTime: Int?

    init() {}

    init?(json: [String: Any]) {
        guard let cards = json["cards"] as? [Any] else { return nil }
        self.cards = cards.compactMap(PulseCard.init(json:))
        unseen = PulseJSON.int(json["unseen"]) ?? 0
        due = PulseJSON.int(json["due"])
        levels = PulseFeedPage.levels(json["levels"])
        let home = (json["home_chat_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        homeChatID = home?.isEmpty == false ? home : nil
        profile = PulseJSON.profile(json["profile"])
        quietNow = (json["quiet_now"] as? String).flatMap(PulseQuietReason.init(rawValue:))
        quietEndsAt = quietNow == nil ? nil : PulseJSON.date(json["quiet_ends_at"])
        let trouble = (json["trouble"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.trouble = trouble?.isEmpty == false ? trouble : nil
        lostAccess = (json["lost_access"] as? [Any] ?? []).compactMap(PulseLostAccess.init(json:))
        night = PulseNight(json: json["night"])
        briefTime = (json["brief_time"] as? String).flatMap(PulseReportTime.minutes)
    }

    static func levels(_ value: Any?) -> [String: PulseLevel] {
        var levels: [String: PulseLevel] = [:]
        for (kind, raw) in value as? [String: Any] ?? [:] {
            if let level = (raw as? String).flatMap(PulseLevel.init(rawValue:)) { levels[kind] = level }
        }
        return levels
    }

    /// The cards' promises by chat, then by Hermes' message id: the chat
    /// shows a Pulse mark on those messages that opens their card.
    var sources: [String: [Int: Int]] {
        var sources: [String: [Int: Int]] = [:]
        // Oldest first, so a message with several cards opens its newest.
        for card in cards.reversed() where !card.chatID.isEmpty {
            if let message = card.messageID { sources[card.chatID, default: [:]][message] = card.id }
        }
        return sources
    }
}

/// GET /pulse/learned.
struct PulseLearned: Equatable {
    var lessons: [PulseLesson] = []
    var levels: [String: PulseLevel] = [:]
    /// What learning holds, strongest first (0.84.0); empty from an older plugin.
    var preferences: [PulsePreference] = []

    init() {}

    init?(json: [String: Any]) {
        guard let lessons = json["lessons"] as? [Any] else { return nil }
        self.lessons = lessons.compactMap(PulseLesson.init(json:))
        levels = PulseFeedPage.levels(json["levels"])
        preferences = (json["preferences"] as? [Any] ?? []).compactMap { PulsePreference(json: $0) }
    }

    /// Under each kind's level in What Pulse learned: what moves it. With a
    /// plugin that learns (`pulse_learns`) the level is the loudest Pulse
    /// gets, and thumbs teach it within that instead of moving the level.
    static func levelsFooter(learns: Bool) -> String {
        learns
            ? AppLocalization.string("The loudest Pulse gets for each. Within that, your thumbs, Do it and Done teach it what to bring up and how loudly.", table: .pulse)
            : AppLocalization.string("Thumbs move these too: two down make it quieter, two up louder.", table: .pulse)
    }

    /// What Pulse learned with no lessons yet. With a plugin that learns, a
    /// plain thumbs teaches Pulse without adding a lesson: only a thumbs
    /// down's reason does.
    static func noLessons(learns: Bool) -> String {
        learns
            ? AppLocalization.string("Nothing yet. When you give a reason with a thumbs down, what it changes shows up here.", table: .pulse)
            : AppLocalization.string("Nothing yet. Rate Pulse's cards and what it learns shows up here.", table: .pulse)
    }

    /// What Pulse learned with nothing that stands out yet.
    static var noPreferences: String {
        AppLocalization.string("Nothing stands out yet. The more you use thumbs, Do it and Done, the more Pulse learns what to bring up.", table: .pulse)
    }
}

/// What Pulse learned about one thing (pulse_prefs, 0.84.0): one of What
/// Pulse learned's preferences, or the biggest part learning played in
/// bringing a card up (its Why?) or keeping something out.
struct PulsePreference: Equatable, Identifiable {
    /// "all" (Pulse's cards in general), "kind", "place" (a chat, an area
    /// of life or where Pulse found it), "timely" ("yes": overdue or due
    /// within a day), "loud" (a kind's loudness from pushes acted on
    /// within the hour), "quiet" (a kind its ignored pushes made quieter,
    /// plugin 0.233.0) or "habit" (the parts of the day a kind's pushes
    /// wait past, since the user rarely acts on them then, plugin 0.237.0).
    let scope: String
    /// The kind, the place ("chat:<profile>:<chat id>", "area:work",
    /// "source:calendar"), or "yes" or "no"; "" for "all".
    let value: String
    /// How far it moves things, in log-odds: above 0, more of it (or louder).
    let effect: Double
    /// The votes behind it lately, and how useful they found it.
    let useful: Double
    let votes: Double
    /// "loud": how many pushes acted on within the hour earned it; "quiet":
    /// how many pushes left alone did.
    let pushCount: Int
    /// A chat's title, for a chat; "" when Pulse doesn't know it.
    let chatTitle: String
    /// "habit": the parts of the day ("morning", "midday", "evening") the
    /// kind's pushes wait past, and the ones the user acts on them in (the
    /// night too, when it's turned off).
    let quietParts: [String]
    let actsIn: [String]

    var id: String { scope + "|" + value }

    /// `chatTitle` names the chat at `chatPlace` (a card's, or a left-out
    /// item's), when the plugin didn't name one.
    init?(json: Any?, chatPlace: String = "", chatTitle: String = "") {
        guard let object = json as? [String: Any], let scope = object["scope"] as? String,
              Self.scopes.contains(scope),
              let effect = PulseJSON.double(object["effect"]) ?? (scope == "habit" ? 0 : nil) else { return nil }
        self.scope = scope
        value = object["value"] as? String ?? ""
        self.effect = effect
        useful = max(0, PulseJSON.double(object["useful"]) ?? 0)
        votes = max(0, PulseJSON.double(object["votes"]) ?? 0)
        pushCount = max(0, PulseJSON.int(object["pushes"]) ?? 0)
        let named = object["chat_title"] as? String ?? ""
        self.chatTitle = named.isEmpty && !chatPlace.isEmpty && value == chatPlace ? chatTitle : named
        quietParts = (object["quiet"] as? [Any] ?? []).compactMap { $0 as? String }.filter(Self.parts.contains)
        // The night too, once the user turned it off: its pushes go out
        // like the day's, so acting there counts (notifier issue 1332).
        actsIn = (object["acts_in"] as? [Any] ?? []).compactMap { $0 as? String }.filter((Self.parts + ["night"]).contains)
        if scope == "habit" && quietParts.isEmpty { return nil }
    }

    private static let scopes: Set<String> = ["all", "kind", "place", "timely", "loud", "quiet", "habit"]
    /// The parts of the day habits time (the night never: it's held anyway).
    private static let parts = ["morning", "midday", "evening"]

    /// A chat's place, as learning names it (pulse_prefs.place).
    static func chatPlace(_ profile: String, _ chatID: String) -> String {
        chatID.isEmpty ? "" : "chat:\(profile):\(chatID)"
    }

    /// Reset takes it back: all but the lean over Pulse's cards in
    /// general, which every vote makes, so only Start over forgets it.
    var canReset: Bool { scope != "all" }

    /// What it's about, as What Pulse learned and Why? name it.
    var subject: String { Self.subject(scope: scope, value: value, chatTitle: chatTitle) }

    static func subject(scope: String, value: String, chatTitle: String) -> String {
        switch scope {
        case "all":
            return AppLocalization.string("Pulse's cards in general", table: .pulse)
        case "kind":
            return AppLocalization.string("“\(PulseCardKind.name(value))” cards", table: .pulse)
        case "loud", "quiet":
            return AppLocalization.string("How loudly “\(PulseCardKind.name(value))” cards come up", table: .pulse)
        case "habit":
            return AppLocalization.string("When “\(PulseCardKind.name(value))” cards notify you", table: .pulse)
        case "timely":
            return value == "yes" ? AppLocalization.string("What's overdue or due within a day", table: .pulse)
                : AppLocalization.string("What isn't due within a day", table: .pulse)
        default:
            if value.hasPrefix("area:") {
                return AppLocalization.string("Things about “\(PulsePlace.area(String(value.dropFirst(5))))”", table: .pulse)
            }
            if value.hasPrefix("source:") {
                return AppLocalization.string("Things from “\(PulsePlace.source(String(value.dropFirst(7))))”", table: .pulse)
            }
            return chatTitle.isEmpty ? AppLocalization.string("Things from a chat", table: .pulse)
                : AppLocalization.string("Things from “\(chatTitle)”", table: .pulse)
        }
    }

    /// Which way it moves things, how strongly, and the votes behind it
    /// lately (as they came, not faded as learning fades them).
    var detail: String {
        if scope == "loud" {
            let louder = AppLocalization.string("Louder", table: .pulse)
            return pushCount > 0
                ? louder + " · " + AppLocalization.string("After \(pushCount) notifications you acted on within the hour", table: .pulse)
                : louder
        }
        if scope == "habit" {
            return (quietParts.map(Self.heldIn) + actsIn.map(Self.actedIn)).filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if scope == "quiet" {
            let quieter = AppLocalization.string("Quieter", table: .pulse)
            return pushCount > 0
                ? quieter + " · " + AppLocalization.string("After \(pushCount) notifications you left alone", table: .pulse)
                : quieter
        }
        var parts = [effect > 0 ? AppLocalization.string("Brings up more", table: .pulse) : AppLocalization.string("Brings up less", table: .pulse), strength]
        if votes > 0 {
            parts.append(AppLocalization.string("Useful \(Self.number(useful)) out of \(Self.number(votes)) lately", table: .pulse))
        }
        return parts.joined(separator: " · ")
    }

    private static func heldIn(_ part: String) -> String {
        switch part {
        case "morning": AppLocalization.string("No notifications in the morning", table: .pulse)
        case "midday": AppLocalization.string("No notifications in the middle of the day", table: .pulse)
        case "evening": AppLocalization.string("No notifications in the evening", table: .pulse)
        default: ""  // parts filters to the three above
        }
    }

    private static func actedIn(_ part: String) -> String {
        switch part {
        case "morning": AppLocalization.string("You act on them in the morning", table: .pulse)
        case "midday": AppLocalization.string("You act on them in the middle of the day", table: .pulse)
        case "evening": AppLocalization.string("You act on them in the evening", table: .pulse)
        case "night": AppLocalization.string("You act on them at night", table: .pulse)
        default: ""
        }
    }

    /// How strongly it moves things, as the notifier's `pulse learned` words it.
    var strength: String {
        let size = abs(effect)
        return size >= 1.5 ? AppLocalization.string("Strong effect", table: .pulse)
            : size >= 0.5 ? AppLocalization.string("Moderate effect", table: .pulse) : AppLocalization.string("Slight effect", table: .pulse)
    }

    /// Votes count Do it and Done as parts of one (opened, something sent,
    /// done), so they can be fractions.
    static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(AppLocalization.formattingLocale))
    }
}

/// Where a learned place points when it isn't a chat: an area of life, or
/// where Pulse found it (pulse_candidates.AREAS and SOURCES).
enum PulsePlace {
    static func area(_ area: String) -> String {
        switch area {
        case "work": AppLocalization.string("Work and career", table: .pulse)
        case "personal": AppLocalization.string("Personal matters", table: .pulse)
        case "health": AppLocalization.string("Health and wellbeing", table: .pulse)
        case "home": AppLocalization.string("Home and household", table: .pulse)
        case "money": AppLocalization.string("Money and finances", table: .pulse)
        case "social": AppLocalization.string("Friends and family", table: .pulse)
        case "travel": AppLocalization.string("Trips and travel", table: .pulse)
        default: AppLocalization.string("Other matters", table: .pulse)
        }
    }

    static func source(_ source: String) -> String {
        switch source {
        case "calendar": AppLocalization.string("Calendar")
        case "reminders": AppLocalization.string("Reminders")
        case "notes": AppLocalization.string("Hermes' notes", table: .pulse)
        case "jobs": AppLocalization.string("Scheduled jobs")
        case "tools": AppLocalization.string("Tools")
        case "inbox": AppLocalization.string("Shortcuts inbox")
        default: AppLocalization.string("Chats")
        }
    }
}

/// Something the latest reports, or the latest look ahead (0.88.0),
/// considered and left out, and why (GET /pulse/left_out, 0.84.0): What
/// Pulse left out lists it, with Bring it up.
struct PulseLeftOut: Equatable, Identifiable {
    /// Its candidate in the journal, which Bring it up names.
    let id: Int
    /// What it's about (a report item's topic, as its card would say).
    let kind: String
    let text: String
    /// Why it stayed out: "quieted" (what the user did with things like
    /// it), "muted" (a "not relevant" rule on its chat), "off" (its kind's
    /// level), "over_limit" (the report was full), "skipped" (the model's
    /// reason, in `skip`), "not_picked", "resting" (rated down or put off,
    /// in `skip`) or "unanswered".
    let decision: String
    let skip: String
    /// What learning held against it, for one learning kept out.
    let learned: PulsePreference?
    let chatTitle: String
    let createdAt: Date?
    /// What left it out: "report", or "look_ahead" (0.88.0: the daily look
    /// two weeks ahead). Before 0.88.0 only reports did, and it's "".
    let from: String
    /// The card Bring it up made of it; nil until then.
    var cardID: Int?

    init?(json: Any) {
        guard let object = json as? [String: Any], let id = PulseJSON.int(object["id"]),
              let text = object["text"] as? String, !text.isEmpty else { return nil }
        self.id = id
        self.text = text
        kind = object["kind"] as? String ?? ""
        decision = object["decision"] as? String ?? ""
        skip = object["skip"] as? String ?? ""
        chatTitle = object["chat_title"] as? String ?? ""
        createdAt = PulseJSON.date(object["created_at"])
        from = object["from"] as? String ?? ""
        cardID = PulseJSON.int(object["card_id"])
        learned = PulsePreference(json: object["learned"],
                                  chatPlace: PulsePreference.chatPlace(object["profile"] as? String ?? "",
                                                                       object["chat_id"] as? String ?? ""),
                                  chatTitle: chatTitle)
    }

    /// Kept out by what the user taught Pulse or set, rather than by the
    /// report's own picking.
    var isKeptOut: Bool { ["quieted", "muted", "off"].contains(decision) }

    /// Left out by the daily look ahead rather than a report.
    var isLookAhead: Bool { from == "look_ahead" }

    /// Why it stayed out, in a line.
    var reason: String {
        switch decision {
        case "quieted": return AppLocalization.string("What you did with cards like this kept it out", table: .pulse)
        case "muted": return AppLocalization.string("You said things from this chat aren't relevant", table: .pulse)
        case "off": return AppLocalization.string("You turned this kind off", table: .pulse)
        case "over_limit":
            return isLookAhead ? AppLocalization.string("Picked, but the look ahead was full", table: .pulse)
                : AppLocalization.string("Picked, but the report was full", table: .pulse)
        case "not_picked":
            return isLookAhead ? AppLocalization.string("Not picked in the look ahead", table: .pulse)
                : AppLocalization.string("Not picked for the report", table: .pulse)
        case "unanswered":
            return isLookAhead ? AppLocalization.string("The look ahead passed over it", table: .pulse)
                : AppLocalization.string("The report passed over it", table: .pulse)
        case "resting":
            return skip == "rated" ? AppLocalization.string("Resting after your thumbs down", table: .pulse)
                : AppLocalization.string("Resting after you said Not now", table: .pulse)
        default:
            switch skip {
            case "done": return AppLocalization.string("Already done", table: .pulse)
            case "covered": return AppLocalization.string("Your calendar, reminders or a scheduled job covers it", table: .pulse)
            // 0.234.0: already being done (a recent chat, background work, or a card's Do it still followed).
            case "underway": return AppLocalization.string("You or Hermes are already on it", table: .pulse)
            case "raised": return AppLocalization.string("Brought up lately, and nothing changed since", table: .pulse)
            case "rated": return AppLocalization.string("You said before that it wasn't useful", table: .pulse)
            case "minor": return AppLocalization.string("Too minor to bring up", table: .pulse)
            // 0.157.7: what fits no card type stays out.
            case "shapeless": return AppLocalization.string("Didn't fit a card type", table: .pulse)
            default: return AppLocalization.string("Pulse chose to leave it out", table: .pulse)
            }
        }
    }
}

extension PulseClient {
    /// `proposals`: the screen shows suggestion cards (0.98.0); without it
    /// the plugin leaves them out and doesn't count them unseen.
    /// `looks`: each card brings its look (0.150.0).
    func feed(proposals: Bool = false, looks: Bool = false) async throws -> PulseFeedPage {
        let response = try await request("\(Self.path)/feed" + Self.feedQuery(proposals: proposals, looks: looks),
                                         "GET", nil)
        guard let page = PulseFeedPage(json: response) else { throw HermesError.invalidResponse }
        return page
    }

    static func feedQuery(proposals: Bool, looks: Bool) -> String {
        let items = [proposals ? "proposals=1" : nil, looks ? "looks=1" : nil].compactMap { $0 }
        return items.isEmpty ? "" : "?" + items.joined(separator: "&")
    }

    /// Add on a suggestion (0.98.0): the plugin asks the phone for the
    /// change from what it kept. The suggestion, with the change's id.
    func addProposal(_ id: Int) async throws -> PulseProposal {
        try await proposal(id, "add")
    }

    /// Not now on a suggestion: it won't be added, and its card goes.
    func dismissProposal(_ id: Int) async throws -> PulseProposal {
        try await proposal(id, "dismiss")
    }

    /// Undo on an added suggestion: the plugin asks the phone to delete it.
    /// The suggestion, with the delete's id.
    func undoProposal(_ id: Int) async throws -> PulseProposal {
        try await proposal(id, "undo")
    }

    private func proposal(_ id: Int, _ action: String) async throws -> PulseProposal {
        let response = try await request("\(Self.path)/proposals/\(id)/\(action)", "POST", [:])
        guard let proposal = PulseProposal(json: response["proposal"]) else { throw HermesError.invalidResponse }
        return proposal
    }

    /// Marks these cards seen, or for nil every card the feed shows:
    /// suggestion cards only with `proposals` (0.98.0), as `feed`.
    func markSeen(_ ids: [Int]?, proposals: Bool = false) async throws {
        var body: [String: Any] = ["ids": ids.map { $0 as Any } ?? NSNull()]
        if proposals { body["proposals"] = true }
        _ = try await request("\(Self.path)/feed/seen", "POST", body)
    }

    /// The lessons the rating made, and for Wrong time, when the card
    /// comes back.
    func rate(card: Int, up: Bool, reason: PulseDownReason? = nil) async throws -> PulseRated {
        var body: [String: Any] = ["card": card, "rating": up ? "up" : "down"]
        if let reason, !up { body["reason"] = reason.rawValue }
        let response = try await request("\(Self.path)/rate", "POST", body)
        return PulseRated(lessons: (response["learned"] as? [Any] ?? []).compactMap(PulseLesson.init(json:)),
                          restUntil: PulseJSON.date(response["rest_until"]))
    }

    /// Marks a card done (a promise behind it closes, no rating), or takes
    /// the mark off; whether it changed.
    @discardableResult
    func markDone(card: Int, done: Bool) async throws -> Bool {
        let response = try await request("\(Self.path)/done", "POST", ["card": card, "done": done])
        return PulseJSON.bool(response["changed"]) ?? false
    }

    /// Done (`.done`) or Not now (`.rest`) on a morning brief's line about
    /// a remembered item, or Undo (nil), plugin 0.253.0: Done closes the
    /// item, Not now keeps it out of the brief and the report for a week;
    /// whether it changed.
    @discardableResult
    func markBriefLine(card: Int, item: Int, mark: PulseBriefLine.Mark?) async throws -> Bool {
        let value: Any
        switch mark {
        case .none: value = NSNull()
        case .done: value = "done"
        case .rest: value = "rest"
        }
        let response = try await request("\(Self.path)/brief_line", "POST", ["card": card, "item": item, "mark": value])
        return PulseJSON.bool(response["changed"]) ?? false
    }

    /// Do it on a card: Pulse reads the chat it opened once Hermes has
    /// answered and marks the card done if it got done. Only the card is
    /// named: a new chat Do it started for an item from no chat is found by
    /// the reminder's words, which it shares with the card (notifier #362).
    func acted(card: Int, chat: PulseActedChat? = nil, newChat: Bool = false) async throws {
        var body: [String: Any] = ["card": card]
        if let chat { body["chat"] = ["profile": chat.profile, "id": chat.id] }
        if newChat, chat == nil { body["new_chat"] = true }
        _ = try await request("\(Self.path)/acted", "POST", body)
    }

    /// Not now: swipes a card away (nothing learned) for 30 minutes
    /// (`half_hour`, `pulse_half_hour`) or until later today, tomorrow or
    /// next week (`until`, 0.78.3), or for good, or puts it
    /// back; whether it changed, and when it comes back.
    @discardableResult
    func dismiss(card: Int, dismissed: Bool, until: PulseRest? = nil) async throws -> PulseDismissal {
        var body: [String: Any] = ["card": card, "dismissed": dismissed]
        if let until { body["until"] = until.rawValue }
        let response = try await request("\(Self.path)/dismiss", "POST", body)
        return PulseDismissal(changed: PulseJSON.bool(response["changed"]) ?? false,
                              restUntil: PulseJSON.date(response["rest_until"]))
    }

    func learned() async throws -> PulseLearned {
        let response = try await request("\(Self.path)/learned", "GET", nil)
        guard let learned = PulseLearned(json: response) else { throw HermesError.invalidResponse }
        return learned
    }

    func undo(lesson: Int) async throws -> PulseLearned {
        let response = try await request("\(Self.path)/learned/undo", "POST", ["id": lesson])
        guard let learned = PulseLearned(json: response) else { throw HermesError.invalidResponse }
        return learned
    }

    func setLevel(_ level: PulseLevel, for kind: String) async throws -> PulseLearned {
        let response = try await request("\(Self.path)/levels", "PUT", ["kind": kind, "level": level.rawValue])
        guard let learned = PulseLearned(json: response) else { throw HermesError.invalidResponse }
        return learned
    }

    /// Forgets what Pulse learned about one thing, or everything for nil
    /// (0.84.0): what's learned now, with the reset among the lessons,
    /// where Undo takes it back.
    func reset(_ preference: PulsePreference?) async throws -> PulseLearned {
        let body: [String: Any] = preference.map { ["scope": $0.scope, "value": $0.value] }
            ?? ["scope": "everything", "value": ""]
        let response = try await request("\(Self.path)/learned/reset", "POST", body)
        guard let learned = PulseLearned(json: response) else { throw HermesError.invalidResponse }
        return learned
    }

    /// What the latest reports left out, and why (0.84.0).
    func leftOut() async throws -> [PulseLeftOut] {
        let response = try await request("\(Self.path)/left_out", "GET", nil)
        guard let entries = response["left_out"] as? [Any] else { throw HermesError.invalidResponse }
        return entries.compactMap(PulseLeftOut.init(json:))
    }

    /// Makes a card on the Pulse screen of something a report left out: the
    /// card, or the one it already became.
    func bringUp(_ id: Int) async throws -> PulseCard {
        let response = try await request("\(Self.path)/left_out/bring_up", "POST", ["id": id])
        guard let raw = response["card"], let card = PulseCard(json: raw) else { throw HermesError.invalidResponse }
        return card
    }
}

extension AppState {
    /// The Pulse screen and its button: wherever the plugin serves the
    /// feed (0.55.0 and later). Until the plugin answers
    /// after a launch or a reconnect, a dashboard that had Pulse keeps it.
    var showsPulseScreen: Bool {
        (showsPulseSettings && notifierPlugin.reports(PulseClient.feedCapability))
            || (pulsePluginUnanswered && pulseHomeChat != nil)
    }

    /// Whether the plugin hasn't answered since the launch or the last reconnect.
    private var pulsePluginUnanswered: Bool { notifierPlugin.state == .unknown }

    /// Pulse's own chat: the feed's, or until the feed is read, the one it named last time here.
    var pulseHomeChat: String? {
        pulseHomeChatID ?? activeDashboardID.flatMap { pulseRememberedHomes[$0.uuidString] }
    }

    /// The profile Pulse runs in, where its chat is: as the feed last named
    /// it on this dashboard, else the default profile, where an older
    /// plugin's Pulse runs (issue 1681).
    var pulseHomeProfile: String {
        activeDashboardID.flatMap { pulseRememberedProfiles[$0.uuidString] } ?? Self.pulseDefaultProfile
    }

    /// A plugin that answered without the feed (or predates reporting):
    /// this dashboard has no Pulse chat to hide or remember.
    func forgetPulseHomeIfGone() {
        guard !pulsePluginUnanswered, !notifierPlugin.reports(PulseClient.feedCapability) else { return }
        if pulseHomeChatID != nil { pulseHomeChatID = nil }
        rememberPulseHome(nil, profile: nil)
        notePulseDue(nil, dashboardID: activeDashboardID)
    }

    /// A plugin that serves Pulse on a dashboard whose Pulse chat this phone
    /// doesn't know yet (a first connection): the feed is read at once, not
    /// only once Chats shows, so the chat Conduit resumes, CarPlay and a
    /// call's chat search can leave Pulse's chat out (#1810).
    func readPulseHomeIfUnknown() {
        guard pulseHomeChat == nil, showsPulseScreen else { return }
        Task { @MainActor [weak self] in await self?.refreshPulseFeed() }
    }

    /// Reads the feed for the button's badge and the chat's Pulse marks.
    /// A failure keeps what was there.
    /// Whether a feed read landed in the last `interval` seconds: the Pulse
    /// page's own read, while it is open, serves the Chats button too.
    func pulseFeedIsFresh(within interval: TimeInterval) -> Bool {
        guard let applied = pulseFeedAppliedAt, applied.dashboard == activeDashboardID else { return false }
        // A clock set back makes the read look newer than now: not fresh.
        let age = Date().timeIntervalSince(applied.at)
        return age >= 0 && age < interval
    }

    func refreshPulseFeed() async {
        guard showsPulseScreen else {
            pulseUnseen = 0
            pulseSources = [:]
            pulseHomeChatID = nil
            if !pulsePluginUnanswered {
                // The plugin said: no Pulse here, nor in the Pulse widget.
                rememberPulseHome(nil, profile: nil)
                notePulseDue(nil, dashboardID: activeDashboardID)
                removePulseWidget()
            }
            return
        }
        let dashboard = activeDashboardID
        let started = Date()
        // Looks off: this read keeps only the counts and sources; the Pulse
        // screen's own load asks for them.
        // The one on screen's own plugin, whichever Pulse the page shows.
        guard let page = try? await pulseClient.feed(proposals: notifierPlugin.reports(PulseClient.proposalsCapability), looks: false),
              activeDashboardID == dashboard else {
            return
        }
        // One applied since this read began (a card just marked done) knows better.
        if let applied = pulseFeedAppliedAt, applied.dashboard == dashboard, applied.at > started { return }
        applyPulseFeed(page)
    }

    func applyPulseFeed(_ page: PulseFeedPage) {
        pulseFeedAppliedAt = (activeDashboardID, Date())
        if pulseUnseen != page.unseen { pulseUnseen = page.unseen }
        notePulseDue(page.due, dashboardID: activeDashboardID)
        let sources = page.sources
        if sources != pulseSources { pulseSources = sources }
        if page.homeChatID != pulseHomeChatID { pulseHomeChatID = page.homeChatID }
        rememberPulseHome(page.homeChatID, profile: page.profile)
        // The Pulse widget reads again when the open cards changed (issue
        // 2190); it shows the one on screen's Pulse, not a chip's.
        if actingOnRuntimeOnScreen { pulseWidgetFeedChanged(page) }
    }

    /// Pulse's own chat: Conduit shows it as the Pulse screen, not in Chats.
    func isPulseHomeChat(_ session: SessionSummary) -> Bool {
        // By the row's own profile: in All a row can be another profile's.
        guard let home = pulseHomeChat, showsPulseScreen, profilesMatch(rowProfile(session), pulseHomeProfile) else {
            return false
        }
        return session.nestingIDs.contains(home)
    }

    /// The same by a chat's id alone (a search hit), in `profile`.
    func isPulseHomeChat(id: String, profile: String) -> Bool {
        guard let home = pulseHomeChat, showsPulseScreen, profilesMatch(profile, pulseHomeProfile) else { return false }
        return id == home || canonicalSessionID(for: id) == home
    }

    /// A reply Pulse pushed from its own chat opens the Pulse screen, where
    /// it is a card. Decisions, calls and chat links still open the chat, and
    /// so does any reply while a sheet is up, which the screen can't cover,
    /// and a push the user answered with Reply.
    func opensPulseScreen(for target: ConduitNotificationTarget) async -> Bool {
        // A Reply's words go in the chat itself (issue 3607), so it opens that.
        guard target.type == "response.ready", target.decision == nil, target.call == nil, !target.isChatLink,
              target.reply == nil,
              target.profile.map({ profilesMatch($0, pulseHomeProfile) }) ?? true,
              showsPulseScreen, !isModalSheetPresented else { return false }
        if pulseHomeChat == nil { await refreshPulseFeed() }
        guard let home = pulseHomeChat, home == target.sessionId || home == target.durableSessionID else {
            return false
        }
        openPulse(card: nil)
        return true
    }

    /// The card a message of the open chat has, by Hermes' message id.
    func pulseCards(forChat sessionID: String?) -> [Int: Int] {
        guard let sessionID, !pulseSources.isEmpty else { return [:] }
        if let cards = pulseSources[sessionID] { return cards }
        return canonicalSessionID(for: sessionID).flatMap { pulseSources[$0] } ?? [:]
    }

    /// Opens the Pulse screen at a card (the Pulse mark on a message).
    func openPulse(card: Int?) {
        pulseOpenRequest = PulseOpenRequest(card: card)
    }

    /// The card links a chat to open: not Pulse's own, which is hidden (a
    /// report's or brief's cards point there), nor a Kanban task's worker,
    /// which Hermes won't reopen as a chat (the card shows its task).
    func pulseCardHasChat(_ card: PulseCard) -> Bool {
        if let runtime = pulseRuntime, runtime !== shownRuntime { return act(onRuntime: runtime) { pulseCardHasChat(card) } }
        return !card.chatID.isEmpty && card.chatID != pulseHomeChat && card.kanbanTask == nil
    }

    /// Whether Do it opens the card's own chat (`picked`: a long press's
    /// pick for this one card). A card whose chat is a messaging platform's
    /// or has gone quiet (`doItElsewhere`, notifier 0.228.0, issue 3827)
    /// goes where a card from no chat goes, Settings > Pulse's Bot Chat or a
    /// new chat, unless its own chat is picked; with an older plugin a card
    /// with a chat always opens it. A scheduled job's run is never opened,
    /// picked or not (issue 5522).
    func pulseDoItOpensOwnChat(_ card: PulseCard, in picked: PulseDoItTarget? = nil) -> Bool {
        if let runtime = pulseRuntime, runtime !== shownRuntime {
            return act(onRuntime: runtime) { pulseDoItOpensOwnChat(card, in: picked) }
        }
        guard pulseCardHasChat(card), !card.isFromScheduledRun else { return false }
        guard pulseDoItGoesPast(chatOf: card) else { return true }
        switch picked ?? pulseDoItLearned(for: card) {
        case .ownChat: return true
        case .newChat, .bot: return false
        case nil: return card.doItElsewhere == nil
        }
    }

    /// Do it can open somewhere other than a card's own chat, and Pulse's
    /// check follows it there (notifier 0.228.0).
    var pulseDoItGoesPastChats: Bool { notifierPlugin.reports(PulseClient.doItElsewhereCapability) }

    /// `pulseDoItGoesPastChats` for this card: a scheduled job's run always,
    /// since only a plugin that follows Do it elsewhere marks one, though
    /// its status read before an update may not say so yet (issue 5522).
    func pulseDoItGoesPast(chatOf card: PulseCard) -> Bool { pulseDoItGoesPastChats || card.isFromScheduledRun }

    /// What Do it leaves in the composer: the card's reminder (or an Ask's
    /// `words`), and, in a chat other than the one it came from, where it
    /// came from, so the model can look there for more (Hermes' session
    /// search) rather than start without it (issue 3827).
    func pulseDoItMessage(_ card: PulseCard, words: String? = nil, in picked: PulseDoItTarget? = nil) -> String {
        let message = words ?? card.actionMessage
        guard pulseCardHasChat(card), !pulseDoItOpensOwnChat(card, in: picked) else { return message }
        return message + "\n\n" + card.cameFromLine
    }

    /// The Kanban task a card from a worker links to, when it was named.
    func pulseCardTask(_ card: PulseCard) -> String? {
        card.kanbanTask.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Done on this card: a follow-up's or a remembered report item's
    /// (0.64.0), or one Pulse found on its own (0.77.0).
    func canMarkPulseCardDone(_ card: PulseCard) -> Bool {
        pulsePlugin.reports(PulseClient.doneCapability)
            && (card.canBeDone || card.isFound && pulsePlugin.reports(PulseClient.foundActionsCapability))
    }

    /// What Not now offers on this dashboard: its times, and +30 minutes where
    /// the plugin reports `pulse_half_hour` along with `pulse_rest` (an older
    /// plugin refuses the time). Whether a card may also be put away for
    /// good is `canPutPulseCardAwayForGood`, which no time changes.
    func pulseRestChoices(now: Date = Date(), night: PulseNight? = nil, brief: Int? = nil,
                          calendar: Calendar = .current) -> [PulseRest] {
        PulseRest.choices(now: now, night: night, brief: brief,
                          halfHour: pulsePlugin.reports(PulseClient.restCapability)
                              && pulsePlugin.reports(PulseClient.halfHourCapability),
                          calendar: calendar)
    }

    /// Not now's "Don't bring it back" on this card: one with no Done (a
    /// whole report), which otherwise could only be put off and came back.
    /// A card with Done has that for good; swiped away with no time, the
    /// thing behind it would only rest a week. It is the plain Not now's
    /// only: Done is Done's own button, a card keeps this eligibility whether
    /// or not +30 minutes is offered, and +30 minutes is never a way to skip
    /// a card for good.
    func canPutPulseCardAwayForGood(_ card: PulseCard) -> Bool {
        !canMarkPulseCardDone(card)
    }

    /// Do it on this card: one about something Pulse remembers, or a report
    /// item Pulse found on its own (0.77.0).
    func canActOnPulseCard(_ card: PulseCard) -> Bool {
        // A calendar entry's card with no named step is a reminder: nothing to do but go.
        guard card.look?.reminder != true else { return false }
        return card.isActionable
            || card.isFound && card.hasReminder && pulsePlugin.reports(PulseClient.foundActionsCapability)
    }

    /// Ask on this card (0.150.0): its chat, or a new one in Pulse's
    /// profile for a card from no chat, gets the pick's words.
    func canAskFromPulseCard(_ card: PulseCard) -> Bool {
        card.look?.ask != nil && !card.isCleared && !card.isProposal
    }

    /// Why? on this card: its reason, what Pulse learned played in it,
    /// which goes with the rest of what learning shows (0.84.0), or what its
    /// turn looked at first (0.96.0).
    func explainsPulseCard(_ card: PulseCard) -> Bool {
        explainsPulseCardReason(card) || (pulseExplainsLearning && card.learned != nil)
            || (pulseLooksFirst && card.lookedText != nil)
    }

    /// A follow-up's reason, or any other card's once the plugin gives each
    /// report item its candidate's reason (0.80.1). A plugin from before
    /// gave report and brief cards stock lines, not reasons.
    func explainsPulseCardReason(_ card: PulseCard) -> Bool {
        !card.why.isEmpty && (card.kind == "followup" || pulsePlugin.reports(PulseClient.cardWhyCapability))
    }

    /// What Pulse learned lists what learning holds with Reset, and What
    /// Pulse left out shows (0.84.0).
    var pulseExplainsLearning: Bool { pulsePlugin.reports(PulseClient.explainsCapability) }

    /// The Pulse screen's + adds something for Pulse to bring up later (0.227.0).
    var pulseTakesAsks: Bool { pulsePlugin.reports(PulseClient.asksCapability) }

    /// Pulse's turns look things up before they write (0.96.0): Settings >
    /// Pulse's switch, and Why? says what a card's turn looked at.
    var pulseLooksFirst: Bool { pulsePlugin.reports(PulseClient.lookCapability) }

    /// An event or reminder a Pulse turn would add comes as a suggestion
    /// card with Add (0.98.0): the feed brings them to an app that asks.
    var pulseSuggests: Bool { pulsePlugin.reports(PulseClient.proposalsCapability) }

    /// Pulse cards carry the pick they were made from (0.150.0): the feed
    /// brings their looks to an app that asks.
    var pulseLooks: Bool { pulsePlugin.reports(PulseClient.looksCapability) }

    /// Pulse reads where the user is with Where you are on (0.100.0):
    /// Settings > Pulse's switch.
    var pulseReadsWhere: Bool { notifierPlugin.reports(PulseClient.whereCapability) }

    /// Settings > Pulse's Hide private reminders on the Lock Screen, and
    /// how much each Pulse push may interrupt (0.104.0).
    var pulseHidesPrivate: Bool { notifierPlugin.reports(PulseClient.privateCapability) }

    /// A thumbs down on this card asks why: a follow-up's, or a report
    /// card's once the plugin acts on its reasons (0.81.1). Before, a report
    /// card's reason changed nothing, so its thumbs down was enough.
    func asksPulseDownReason(_ card: PulseCard) -> Bool {
        card.kind == "followup" || card.isNoticed && pulsePlugin.reports(PulseClient.learnsCapability)
    }

    /// The reasons a thumbs down offers: Wrong time once the plugin picks
    /// the time (0.86.0).
    var pulseDownReasons: [PulseDownReason] {
        PulseDownReason.offered(knowsHours: pulsePlugin.reports(PulseClient.hoursCapability))
    }

    /// Settings > Calendar & phone > People says Pulse brings up the picked
    /// people's birthdays: where Pulse shows, with a plugin that does (0.88.0).
    var pulseBringsUpBirthdays: Bool {
        showsPulseSettings && notifierPlugin.reports(PulseClient.datesCapability)
    }

    /// Settings > Shortcuts inbox says Pulse keeps the deadlines it finds
    /// there, and deleting an event deletes them: where Pulse shows, with a
    /// plugin that does (0.90.0).
    var pulseKeepsInboxDeadlines: Bool {
        showsPulseSettings && notifierPlugin.reports(PulseClient.inboxCapability)
    }

    /// The same for the inbox Settings > Shortcuts inbox shows (`scope`):
    /// only the active dashboard's, the one whose plugin answered, and only
    /// Pulse's own profile's, the one inbox Pulse reads.
    func pulseKeepsDeadlines(from scope: ShortcutInboxScope?) -> Bool {
        guard pulseKeepsInboxDeadlines, let scope, scope.dashboardID == activeDashboardID else { return false }
        return profilesMatch(scope.profile, pulseHomeProfile)
    }

    /// Opens the chat a card came from.
    /// It opens at the message the card came from, as an artifact's Show
    /// in chat does, whatever the chat would otherwise land on.
    func openPulseCardChat(_ card: PulseCard) {
        guard pulseCardHasChat(card) else { return }
        pendingArtifactReveal = card.messageID.map { ArtifactReveal(messageID: $0, opening: card.chatID) }
        openAppLink(.session(id: card.chatID, profile: card.profile.isEmpty ? pulseHomeProfile : card.profile))
    }

    /// Opens the Kanban task a card from its worker names, in Tasks.
    func openPulseCardTask(_ card: PulseCard) {
        guard let task = pulseCardTask(card) else { return }
        kanbanTaskOpenRequest = KanbanTaskOpenRequest(taskID: task, dashboardID: activeDashboardID)
    }

    /// Do it: opens the chat the card came from with the reminder in its
    /// composer, ready to send. A card from no chat (a report item from the
    /// calendar, reminders or the Shortcuts inbox) or from a Kanban task's
    /// worker gets a new chat in Pulse's
    /// profile, where Pulse reads what came of it, and only the chat that
    /// New Chat made gets the reminder (startPulseNewChat). False when no
    /// chat opened.
    /// `words`: an Ask's (0.150.0), left in the composer in place of the
    /// card's reminder, for the user to change before sending.
    /// `picked`: where a card from no chat goes this once (a long press on
    /// Do it), in place of Settings > Pulse's choice (`pulseDoItBot`). A
    /// bot's Bot Chat opens as its Bots row opens it.
    func actOnPulseCard(_ card: PulseCard, words: String? = nil, in picked: PulseDoItTarget? = nil) async -> Bool {
        await doPulseCard(card, words: words, in: picked) != nil
    }

    /// As `actOnPulseCard`, with what it opened: the Bot Chat it opened for
    /// acted to name, resolved here rather than before the tap's hop, so a
    /// roster change meanwhile can't make acted name another chat. Nil when
    /// no chat opened.
    func doPulseCard(_ card: PulseCard, words: String? = nil, in picked: PulseDoItTarget? = nil) async -> PulseDoItOpened? {
        guard words != nil ? canAskFromPulseCard(card) : canActOnPulseCard(card),
              pulseNewChatRefusal(for: card, in: picked) == nil else { return nil }
        let dashboard = activeDashboardID
        var chat: PulseActedChat?
        var newChat = false
        if pulseDoItOpensOwnChat(card, in: picked) {
            openPulseCardChat(card)
            guard await waitForOpenChat(card.chatID, on: dashboard) else { return nil }
        } else if let bot = pulseDoItBot(for: card, in: picked) {
            guard await openBotChat(for: bot), activeDashboardID == dashboard else { return nil }
            // As a bot link's open: its chat comes forward over the Pulse screen.
            dismissSidebarDrawer()
            chat = pulseActedChat(in: bot)
        } else {
            if !profilesMatch(activeProfile, pulseHomeProfile) {
                // The switch returns with Pulse's profile connected and its chat open.
                guard await switchProfileForPulse(), activeDashboardID == dashboard,
                      profilesMatch(activeProfile, pulseHomeProfile) else { return nil }
            }
            guard await startPulseNewChat() != nil, activeDashboardID == dashboard else { return nil }
            // In place of the card's own chat: Pulse's check finds it by its subject.
            newChat = pulseCardHasChat(card)
        }
        prefillComposer(pulseDoItMessage(card, words: words, in: picked))
        return PulseDoItOpened(chat: chat, newChat: newChat)
    }

    /// Why Do it can't start a new chat for a card from no chat right now,
    /// for the Pulse screen to say before a chat covers it; nil when it can,
    /// or when the card has a chat of its own. Do it starts its chat only
    /// when New Chat can start one at once (startPulseNewChat, by
    /// canStartNewChatNow): connecting or synchronizing, New Chat would make
    /// one that waits, and a New Chat already starting or waiting comes
    /// first. From another profile, a call stops the switch, as it does New
    /// Chat's (startNewChat(inProfile:)).
    /// A card going to a bot's Bot Chat (`pulseDoItBot`) needs only the
    /// connection: its open says the rest.
    func pulseNewChatRefusal(for card: PulseCard, in picked: PulseDoItTarget? = nil) -> String? {
        guard !pulseDoItOpensOwnChat(card, in: picked) else { return nil }
        if pulseDoItBot(for: card, in: picked) != nil {
            return isConnected ? nil : Self.connectToChatWithBotsMessage
        }
        // The bot Settings picked, while the bot list couldn't say whether
        // it's still there, or one picked from the long press that's gone
        // since: never a new chat in its place.
        if picked == nil, pulseDoItLearned(for: card) == nil, let name = pulseDoItBotUnconfirmed {
            // A read still in flight will answer: worth a retry (issue 2215).
            if botModePhase == .loading {
                return AppLocalization.string("\(name)'s Bot Chat is still loading. Try again in a moment.", table: .pulse)
            }
            return AppLocalization.string("Could not open \(name)'s Bot Chat.")
        }
        if case .bot(let name) = picked {
            return AppLocalization.string("Could not open \(name)'s Bot Chat.")
        }
        // Any call, a call kept across the switch too: New Chat can't start
        // one while a call runs, so the switch would land on no chat.
        if !profilesMatch(activeProfile, pulseHomeProfile), isVoiceCallInProgress {
            return AppLocalization.string("End the call to open a chat in another profile.")
        }
        guard isConnected || isConnecting else {
            return AppLocalization.string("Couldn't start a new chat. Check your connection and try again.")
        }
        if isProfileSwitching {
            return AppLocalization.string("Wait for the workspace switch to finish before starting a conversation.")
        }
        // Connecting, synchronizing, an offline copy on screen, or no client yet.
        if !canStartNewChatNow {
            return AppLocalization.string("Conduit is still connecting to your dashboard. Try again in a moment.")
        }
        if isStartingNewChat || showsPendingNewChat {
            return AppLocalization.string("Another new chat is starting. Try again in a moment.", table: .pulse)
        }
        return nil
    }

    /// The bots Do it can go to for a card from no chat: every bot the Bots
    /// list shows, once the plugin reads the chat Do it names (0.164.0).
    /// Empty otherwise, and Do it starts a new chat as before.
    var pulseDoItBotChoices: [BotProfile] {
        guard notifierPlugin.reports(PulseClient.actedChatCapability) else { return [] }
        return shownBotRoster.filter { !$0.isHiddenByMeta }
    }

    /// Settings > Pulse's choice on this dashboard, while that bot is still
    /// one of the choices; nil for a new chat.
    var pulseDoItBot: BotProfile? {
        guard let name = activeDashboardID.flatMap({ pulseDoItBots[$0.uuidString] }) else { return nil }
        return pulseDoItBotChoices.first { $0.name == name }
    }

    /// The bot Settings > Pulse picked, by name, when the bot list hasn't
    /// been read on this dashboard (a failed or unanswered read), so it
    /// can't say whether that bot is still there; nil when it's a choice,
    /// none is picked, or the list was read and the bot is gone or hidden
    /// (then Do it starts a new chat). A gateway that can't host bots has
    /// answered too: no bot is there.
    var pulseDoItBotUnconfirmed: String? {
        guard notifierPlugin.reports(PulseClient.actedChatCapability),
              let name = activeDashboardID.flatMap({ pulseDoItBots[$0.uuidString] }),
              pulseDoItBot == nil, botModePhase != .available, botModePhase != .gatewayUnsupported else { return nil }
        return name
    }

    /// Whether Settings > Pulse has a bot saved on this dashboard, a choice
    /// now or not: its row stays so New chat can clear it.
    var pulseDoItBotSaved: Bool { pulseDoItBotSavedName != nil }

    /// The bot Settings > Pulse has saved on this dashboard, a choice now or
    /// not, for its row to show rather than New chat while it stays saved.
    var pulseDoItBotSavedName: String? {
        guard notifierPlugin.reports(PulseClient.actedChatCapability) else { return nil }
        return activeDashboardID.flatMap { pulseDoItBots[$0.uuidString] }
    }

    /// The bot whose Bot Chat Do it opens for `card`: none for a card whose
    /// own chat Do it opens, else the one picked this once, else Settings >
    /// Pulse's.
    func pulseDoItBot(for card: PulseCard, in picked: PulseDoItTarget? = nil) -> BotProfile? {
        guard !pulseDoItOpensOwnChat(card, in: picked) else { return nil }
        switch picked ?? pulseDoItLearned(for: card) {
        case .newChat, .ownChat: return nil
        case .bot(let name): return pulseDoItBotChoices.first { $0.name == name }
        case nil: return pulseDoItBot
        }
    }

    /// Where Do it goes for `card` with no pick of the user's: where it last
    /// got a card of the kind done (`doItLike`), while that place is still
    /// there (the bot one of `pulseDoItBotChoices`, the card's own chat one
    /// Do it can open); nil, and Settings > Pulse's pick, otherwise.
    func pulseDoItLearned(for card: PulseCard) -> PulseDoItTarget? {
        guard let like = card.doItLike else { return nil }
        switch like.route {
        case .bot:
            let bots = pulseDoItBotChoices
            let bot = like.profile.isEmpty ? bots.first(where: \.isDefault) : bots.first(where: { $0.name == like.profile })
            return bot.map { .bot($0.name) }
        case .newChat:
            return .newChat
        case .ownChat:
            return pulseCardHasChat(card) && !card.isFromScheduledRun && pulseDoItGoesPast(chatOf: card) ? .ownChat : nil
        }
    }

    /// The line a card shows when Do it goes where it last got the kind
    /// done and that isn't where it would go otherwise; nil when it isn't.
    func pulseDoItLikeLastTime(_ card: PulseCard) -> String? {
        if let runtime = pulseRuntime, runtime !== shownRuntime {
            return act(onRuntime: runtime) { pulseDoItLikeLastTime(card) }
        }
        guard let learned = pulseDoItLearned(for: card) else { return nil }
        // Where it would go with nothing learned: its own chat, else Settings > Pulse's bot or a new chat.
        let ownByDefault = pulseDoItOpensOwnChatByDefault(card)
        let usual = (opensOwn: ownByDefault, bot: ownByDefault ? nil : pulseDoItBot)
        switch learned {
        case .bot(let name):
            guard usual.bot?.name != name,
                  let bot = pulseDoItBotChoices.first(where: { $0.name == name }) else { return nil }
            return AppLocalization.string("Do it goes to \(bot.displayLabel)'s Bot Chat, like last time", table: .pulse)
        case .newChat:
            guard usual.opensOwn || usual.bot != nil else { return nil }
            return AppLocalization.string("Do it opens a new chat, like last time", table: .pulse)
        case .ownChat:
            guard !usual.opensOwn else { return nil }
            return AppLocalization.string("Do it opens its chat, like last time", table: .pulse)
        }
    }

    /// Whether Do it would open the card's own chat with nothing learned.
    private func pulseDoItOpensOwnChatByDefault(_ card: PulseCard) -> Bool {
        guard pulseCardHasChat(card) else { return false }
        return !pulseDoItGoesPast(chatOf: card) || card.doItElsewhere == nil
    }

    /// The chat Do it opened in `bot`'s profile, for acted to name, so
    /// Pulse's check reads it there; nil for a new chat, which the check
    /// finds by its subject.
    func pulseActedChat(in bot: BotProfile?) -> PulseActedChat? {
        guard let bot, let open = activeSessionId else { return nil }
        return PulseActedChat(profile: bot.name, id: canonicalSessionID(for: open) ?? open)
    }

    /// Waits up to ten seconds for `chatID` to be the open chat. Gives up
    /// when the task is cancelled or the dashboard changes meanwhile, so a
    /// same-named chat elsewhere never gets the text.
    private func waitForOpenChat(_ chatID: String, on dashboard: UUID?) async -> Bool {
        for _ in 0..<40 {
            guard activeDashboardID == dashboard, !Task.isCancelled else { return false }
            if activeSessionId == chatID || activeSessionId.flatMap({ canonicalSessionID(for: $0) }) == chatID {
                return true
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return false
            }
        }
        return false
    }
}

/// Where Do it last got a card of a kind done, as the feed's "do_it_like"
/// says (notifier 0.235.0).
struct PulseDoItLike: Equatable {
    enum Route: String { case bot, newChat = "new", ownChat = "own" }
    let route: Route
    /// The bot's profile for `.bot`, "" for the main one.
    let profile: String

    init(route: Route, profile: String = "") {
        self.route = route
        self.profile = profile
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let raw = object["route"] as? String,
              let route = Route(rawValue: raw) else { return nil }
        self.init(route: route, profile: object["profile"] as? String ?? "")
    }
}

/// Where Do it goes for a Pulse card, picked for one card.
enum PulseDoItTarget: Equatable {
    /// The chat the card came from (notifier 0.228.0, issue 3827).
    case ownChat
    case newChat
    /// A bot's Bot Chat, by its profile name.
    case bot(String)
}

/// What Do it opened: the Bot Chat it opened for acted to name, nil for a
/// new chat or the card's own; `newChat` when a new chat took the place of
/// the card's own chat, which acted says (issue 3827).
struct PulseDoItOpened {
    let chat: PulseActedChat?
    var newChat = false
}

/// The chat Do it used for a card from no chat, as acted names it.
struct PulseActedChat: Equatable {
    let profile: String
    let id: String
}

/// A request to show the Pulse screen, at a card or at the top.
struct PulseOpenRequest: Equatable {
    let id = UUID()
    let card: Int?
}

extension PulseClient {
    /// The plugin serves the feed, ratings and lessons (0.55.0).
    static let feedCapability = "pulse_feed"
    /// Settings > Pulse picks Pulse's model (0.57.0).
    static let modelCapability = "pulse_model"
    /// Settings > Pulse sets how much Pulse nudges and its daily token budgets (0.63.0).
    static let nudgeCapability = "pulse_nudge"
    /// Follow-up cards can be marked done (0.64.0).
    static let doneCapability = "pulse_done"
    /// After Do it, Pulse marks the card done itself once the chat shows it (0.64.0).
    static let actedCapability = "pulse_acted"
    /// Acted takes the chat Do it used for a card from no chat (a bot's Bot
    /// Chat), which Pulse's check reads (0.164.0).
    static let actedChatCapability = "pulse_acted_chat"
    /// Do it on a card from a chat can go elsewhere, and the feed says when
    /// it does by default (issue 3827).
    static let doItElsewhereCapability = "pulse_do_it_elsewhere"
    /// Feed cards carry "do_it_like", where Do it last got the kind done (0.235.0).
    static let doItLikeCapability = "pulse_do_it_like"
    /// Cards can be swiped away, and briefs name the cards they brought (0.68.0).
    static let dismissCapability = "pulse_dismiss"
    /// The morning brief comes every day with what's still open (0.76.0).
    static let dailyBriefCapability = "pulse_daily_brief"
    /// Done and Do it take report items Pulse found on its own, and one found
    /// in a chat points at that chat (0.77.0).
    static let foundActionsCapability = "pulse_found_actions"
    /// Settings > Pulse takes a note to Pulse, in the user's own words (0.78.2).
    static let noteCapability = "pulse_note"
    /// Not now asks until when: later today, tomorrow or next week, and the
    /// card comes back as new then (0.78.3).
    static let restCapability = "pulse_rest"
    /// Not now also offers +30 minutes: `until: "half_hour"`, back as new
    /// exactly 1800 seconds on, night or not. A plugin without it refuses
    /// that time, so the app never offers it there.
    static let halfHourCapability = "pulse_half_hour"
    /// The Pulse screen's + adds something for Pulse to bring up later, as
    /// "@pulse" does in a chat (0.227.0, notifier issue 1274).
    static let asksCapability = "pulse_asks"
    /// A report card's why is its reason (why now, where it came from),
    /// for Why? on the card (0.80.1).
    static let cardWhyCapability = "pulse_card_why"
    /// Quiet times: quiet days and a vacation in Settings > Pulse, and Quiet
    /// for today on the Pulse screen and on a Pulse notification (0.80.2).
    static let quietCapability = "pulse_quiet"
    /// Leave out takes one profile in or out, keeping the rest of the
    /// stored list (0.196.6, issue 3269).
    static let exclusionToggleCapability = "pulse_profile_exclusion_toggle"
    /// Pulse learns from thumbs, Do it and Done what to bring up and how
    /// loudly, and a kind's level is the loudest it gets (0.81.1).
    static let learnsCapability = "pulse_learns"
    /// Pulse shows what it learned: a card's part learning played, what
    /// learning holds with reset, and what the reports left out with Bring
    /// it up (0.84.0).
    static let explainsCapability = "pulse_explains"
    /// Pulse picks the time: the night in Settings > Pulse, waits while the
    /// user is busy, and a thumbs down's Wrong time (0.86.0).
    static let hoursCapability = "pulse_hours"
    /// Pulse brings up birthdays and anniversaries every year, the picked
    /// people's included, and looks two weeks ahead once a day; What Pulse
    /// left out says what the look ahead left out (0.88.0).
    static let datesCapability = "pulse_dates"
    /// Pulse memory keeps deadlines from the Shortcuts inbox, like a trial
    /// ending or a bill due: Settings > Pulse's switch, What Pulse
    /// remembers' Deadlines, and deadline cards with a level of their own
    /// in What Pulse learned (0.90.0).
    static let inboxCapability = "pulse_inbox"
    /// Pulse's report, brief and follow-up turns look things up before they
    /// write (calendar, phone and contacts reads, Maps between named places,
    /// web search on a follow-up), switched in Settings > Pulse, and each
    /// card says what its turn looked at (0.96.0).
    static let lookCapability = "pulse_look"
    /// An event or reminder a Pulse turn would add is a suggestion on a card
    /// of its own, with Add, Not now and Undo (0.98.0).
    static let proposalsCapability = "pulse_proposals"
    /// Pulse reads where the user is with Where you are on: Settings >
    /// Pulse's switch, a remembered item's place in What Pulse remembers,
    /// and "where you are" in what a card's turn looked at (0.100.0).
    static let whereCapability = "pulse_where"
    /// Hide private reminders on the Lock Screen: Settings > Pulse's switch,
    /// and a private push's body in the app's language (0.104.0).
    static let privateCapability = "pulse_private"
    /// Cards drawn from their picks: a shape with its facts, Ask and the
    /// pick's other actions, the morning brief in parts (0.150.0).
    static let looksCapability = "pulse_looks"
}

/// What Not now puts a card off until, as the plugin names it. Wrong time
/// puts a card away until a time of the plugin's, told the same way.
/// `timedRests` are the three times every plugin with `pulse_rest` takes;
/// `halfHour` is offered only through `choices(halfHour: true)`, for a
/// plugin that reports `pulse_half_hour`.
enum PulseRest: String, CaseIterable, Identifiable {
    case halfHour = "half_hour"
    case laterToday = "later_today"
    case tomorrow
    case nextWeek = "next_week"

    /// The times a plugin from before `pulse_half_hour` takes, in menu order.
    /// `allCases` keeps all four, so a surface that walks every rest names
    /// the half hour too (issue 4566).
    static let timedRests: [PulseRest] = [.laterToday, .tomorrow, .nextWeek]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .halfHour: AppLocalization.string("+30 minutes", table: .pulse)
        case .laterToday: AppLocalization.string("Later today", table: .pulse)
        case .tomorrow: AppLocalization.string("Tomorrow", table: .pulse)
        case .nextWeek: AppLocalization.string("Next week", table: .pulse)
        }
    }

    /// The Undo bar's line once a card is put off.
    var undoMessage: String {
        switch self {
        case .halfHour: AppLocalization.string("Put off for 30 minutes. It comes back as new then.", table: .pulse)
        case .laterToday: AppLocalization.string("Put off until later today. It comes back as new then.", table: .pulse)
        case .tomorrow: AppLocalization.string("Put off until tomorrow. It comes back as new then.", table: .pulse)
        case .nextWeek: AppLocalization.string("Put off until next week. It comes back as new then.", table: .pulse)
        }
    }

    /// What the dialog offers: later today only while it is still today's
    /// to give. The plugin gives three hours, by 23:00 and by the night's
    /// start (0.86.0), and never under half an hour, so from half an hour
    /// before then it makes it tomorrow. At night it gives ten minutes
    /// before the next morning brief (`brief`, minutes into the day; 07:00,
    /// the brief's own default, when the feed doesn't say), so once today's
    /// brief has gone, or is under forty minutes away, it's tomorrow's, as
    /// Tomorrow is. It would say tomorrow twice. With `halfHour` (the plugin
    /// reports `pulse_half_hour`) +30 minutes comes first, at any hour: it
    /// is exactly 1800 seconds, so no night, 23:00 or brief moves it. It
    /// defaults to false, so a caller that doesn't know the capability
    /// offers what it always did.
    static func choices(now: Date = Date(), night: PulseNight? = nil, brief: Int? = nil, halfHour: Bool = false,
                        calendar: Calendar = .current) -> [PulseRest] {
        let timed = timedChoices(now: now, night: night, brief: brief, calendar: calendar)
        return halfHour ? [PulseRest.halfHour] + timed : timed
    }

    private static func timedChoices(now: Date, night: PulseNight?, brief: Int?, calendar: Calendar) -> [PulseRest] {
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        var end = 23 * 60
        if let night {
            if night.contains(minute) {
                let today = (brief ?? 7 * 60) - 10 - minute >= 30
                return today ? timedRests : [.tomorrow, .nextWeek]
            }
            if night.start > minute { end = min(end, night.start) }
        }
        return minute >= end - 30 ? [.tomorrow, .nextWeek] : timedRests
    }

    /// The Undo bar's line for a card just put off. +30 minutes keeps what
    /// was chosen: its time can cross midnight, and the day it lands on
    /// isn't what the user asked for ("tomorrow" at 23:50 would be wrong).
    /// Any other time, and one the app didn't choose (Wrong time's), says the
    /// time the plugin set (`returning`), as later today asked for at 22:40
    /// comes back tomorrow.
    static func undoMessage(chosen: PulseRest?, back: Date, now: Date = Date(),
                            calendar: Calendar = .current) -> String {
        if chosen == .halfHour { return PulseRest.halfHour.undoMessage }
        return returning(back, now: now, calendar: calendar).undoMessage
    }

    /// The choice a time the plugin set comes to, for the Undo bar (Not
    /// now's or Wrong time's): later today, tomorrow, or next week (the
    /// brief's day a week on). It never says +30 minutes: a time alone can't
    /// tell it from later today, or from tomorrow across midnight, so a caller
    /// that knows the choice uses `undoMessage(chosen:back:)`.
    static func returning(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> PulseRest {
        switch Self.days(to: date, now: now, calendar: calendar) {
        case ...0: .laterToday
        case 1: .tomorrow
        default: .nextWeek
        }
    }

    /// When a card put off, by Not now or Wrong time, comes back, as its
    /// cleared row says it: later today, tomorrow, a weekday this week, or
    /// next week.
    static func backText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let ahead = Self.days(to: date, now: now, calendar: calendar)
        if ahead <= 0 { return AppLocalization.string("Back later today", table: .pulse) }
        if ahead == 1 { return AppLocalization.string("Back tomorrow", table: .pulse) }
        if ahead < 7 {
            let weekday = Date.FormatStyle(locale: AppLocalization.formattingLocale, calendar: calendar,
                                           timeZone: calendar.timeZone).weekday(.wide)
            return AppLocalization.string("Back on \(date.formatted(weekday))", table: .pulse)
        }
        return AppLocalization.string("Back next week", table: .pulse)
    }

    /// Days from `now` to `date`'s day, not from the clock: a time already
    /// past is today.
    static func days(to date: Date, now: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }
}

/// The plugin's answer to Not now or Put back.
struct PulseDismissal: Equatable {
    let changed: Bool
    let restUntil: Date?
}

/// The plugin's answer to a rating.
struct PulseRated: Equatable {
    let lessons: [PulseLesson]
    /// Wrong time put the card away until then (0.86.0).
    let restUntil: Date?
}

/// The server derives the request from the original card. No prompt is
/// posted from this device, and a preview never grants a second tap.
struct PulseBackground: Equatable {
    let profile: String
    let revision: String

    init?(json: Any?) {
        guard let object = json as? [String: Any], let profile = object["profile"] as? String,
              !profile.isEmpty, let revision = object["revision"] as? String,
              Self.token(revision) else { return nil }
        self.profile = profile
        self.revision = revision
    }

    private static func token(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    enum Answer: Equatable {
        case review(String, String)
        case task(String)
    }

    @MainActor func read(_ client: PulseClient, card: Int, confirm: String? = nil) async throws -> Answer {
        guard let name = profile.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw URLError(.badURL)
        }
        var body: [String: Any] = ["card": card, "revision": revision]
        if let confirm { body["confirm"] = confirm }
        let result = try await client.request("\(PulseClient.path)/background?conduit_profile=\(name)", "POST", body)
        guard result["ok"] as? Bool == true else { throw URLError(.badServerResponse) }
        if let ref = result["ref"] as? String, ref.first == "W", ref.count > 1,
           ref.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) { return .task(ref) }
        guard confirm == nil, result["profile"] as? String == profile,
              let text = result["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = result["confirm"] as? String, Self.token(key) else { throw URLError(.badServerResponse) }
        return .review(text, key)
    }
}
