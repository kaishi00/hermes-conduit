//
//  PresentedScreens.swift
//  Conduit
//
//  Screens Hermes asks this iPhone to present (V2 phase 4). The first one
//  is a confirmation: Hermes is about to do something the user should OK
//  (send a message, buy, delete) and asks with a title, a preview of what
//  will happen and a label for the action. The user answers by tap, or out
//  loud during a live call; Hermes reads the answer with its
//  `conduit_present` tool. Nothing is confirmed without a tap or the user's
//  own spoken yes. (designs/v2-phase4-presented-screens.md)
//

import Foundation
import UIKit

/// Where a Go confirmation opens Apple Maps (`conduit_maps` navigate): the
/// place as Hermes named it and how to travel.
struct PresentedMapsTarget: Equatable {
    let to: String
    let mode: MapsRequest.Mode

    init(to: String, mode: MapsRequest.Mode = .driving) {
        self.to = to
        self.mode = mode
    }

    init?(json: Any?) {
        guard let entry = json as? [String: Any],
              let to = (entry["to"] as? String).flatMap({ MapsText.cleanOrNil($0, limit: MapsPlaceRef.maxTextLength) })
        else { return nil }
        var mode = MapsRequest.Mode.driving
        if let name = entry["mode"] as? String {
            guard let chosen = MapsRequest.Mode(rawValue: name.lowercased()) else { return nil }
            mode = chosen
        }
        self.init(to: to, mode: mode)
    }
}

/// The room a room's ask comes from (Linked Rooms, Ask me first): your agent
/// in a room with other people's agents asks before it shares something
/// personal about you.
struct PresentedRoom: Equatable {
    let id: String
    let name: String
    /// Run work's ask (plugin 0.137+): your agent asks before it starts work
    /// for the room, or sends to it, answered Start, Change it or Don't start.
    let work: Bool

    init(id: String, name: String, work: Bool = false) {
        self.id = id
        self.name = name
        self.work = work
    }

    /// Any room the host names makes it a room's ask, even one without an id:
    /// never an ordinary confirmation whose Edit opens the room's hidden chat.
    init?(json: Any?) {
        guard let entry = json as? [String: Any] else { return nil }
        let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(id: id, name: String(name.prefix(80)), work: entry["work"] as? Bool == true)
    }
}

/// The Link a Link's ask comes from (asks between linked agents, C7): a
/// linked person's Hermes asks yours, and what the plugin's rule would answer
/// waits for you. Only an answer there is to Share: a question has none, so
/// it's answered with Say instead or Don't share.
/// A computer's ask (Control from Hermes, plugin 0.205+): may a chat's bot
/// control the user's computer, where they run Conduit for desktop? The
/// computer asks too; the first answer counts.
struct PresentedComputer: Equatable {
    let id: String
    /// The computer's name. The prompt's title already says it ("Allow
    /// Atlas to control Asuka?"); kept from the payload with `bot`.
    let name: String
    /// The bot asking, as the Bots list names it; empty for the main one.
    let bot: String
    /// Run on this computer's ask (plugin `run-asks`, notifier#1958): may
    /// the bot work on that computer (its commands and files)? Answered with
    /// Allow Once, Allow in This Chat or Don't Allow, as on the computer.
    let run: Bool

    init(id: String, name: String, bot: String, run: Bool = false) {
        self.id = id
        self.name = name
        self.bot = bot
        self.run = run
    }

    init?(json: Any?) {
        guard let entry = json as? [String: Any],
              let id = (entry["computer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty
        else { return nil }
        let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bot = (entry["bot"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(id: id, name: String(name.prefix(80)), bot: String(bot.prefix(80)), run: entry["kind"] as? String == "run")
    }
}

struct PresentedLink: Equatable {
    let id: String
    let name: String
    /// Whether there's an answer to Share (the host refuses a confirm
    /// otherwise).
    let share: Bool

    init(id: String, name: String, share: Bool) {
        self.id = id
        self.name = name
        self.share = share
    }

    /// Any Link the host names makes it a Link's ask, even one that can't be
    /// read; one that doesn't say there's something to share has nothing
    /// to Share.
    init?(json: Any?) {
        guard let json, !(json is NSNull) else { return nil }
        let entry = json as? [String: Any] ?? [:]
        let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(id: id, name: String(name.prefix(80)), share: entry["share"] as? Bool == true)
    }
}

/// Something Hermes put on the screen of the user's voice call with
/// `conduit_show`: a table, steps, a chart. Shown once, never answered.
struct PresentedCard: Identifiable, Equatable {
    /// The Hermes tool that shows one.
    static let toolName = "conduit_show"

    let id: String
    let title: String
    /// What to show, as Markdown.
    let markdown: String
    /// Maps and places drawn above the Markdown, as the card schema
    /// normalized them.
    let cards: [[String: Any]]

    init(id: String, title: String, markdown: String, cards: [[String: Any]] = []) {
        self.id = id
        self.title = title
        self.markdown = markdown
        self.cards = cards
    }

    init?(json: Any?) {
        guard let entry = json as? [String: Any],
              let id = entry["id"] as? String, !id.isEmpty,
              let markdown = (entry["markdown"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !markdown.isEmpty else { return nil }
        let cards = RichCardSchema.bundled?.normalizeCards(entry["cards"]) ?? []
        // Markdown that's only the cards' own text (plugin 0.45.1+) would
        // show the places twice beside the drawn cards.
        let isFallback = !cards.isEmpty && entry["fallback"] as? Bool == true
        self.init(id: id, title: (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                  markdown: isFallback ? "" : markdown, cards: cards)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.markdown == rhs.markdown
            && RichCard.cards(lhs.cards) == RichCard.cards(rhs.cards)
    }
}

/// One confirmation Hermes is waiting on.
struct PresentedConfirm: Identifiable, Equatable {
    let id: String
    let title: String
    /// What will happen, as Markdown.
    let preview: String
    /// The primary action's label ("Send").
    let actionLabel: String
    /// Short phrases that confirm it out loud ("send it").
    let spokenYes: [String]
    /// The chat it came from, if any.
    let sessionID: String?
    let expiresAt: Date?
    /// A Go confirmation: confirming opens Apple Maps here.
    let maps: PresentedMapsTarget?
    /// A room's ask: the preview is what your agent would share there, and
    /// Say instead answers with what to say, never by opening the room's
    /// hidden chat.
    let room: PresentedRoom?
    /// A Link's ask: a linked person's Hermes asks yours. The preview is the
    /// answer to Share, or their question when there's none.
    let link: PresentedLink?
    /// A computer's ask: Allow or Don't Allow, nothing to edit.
    let computer: PresentedComputer?
    /// The Hermes profile that asked, whose exchange it came down in and
    /// whose answer it is (issue 4547).
    var profile: String
    /// Another combined dashboard kept connected that asked, exchanged
    /// through its kept connection with no switch (#4551's gap); nil for
    /// the dashboard on screen's.
    var farDashboard: UUID?

    init(id: String, title: String, preview: String, actionLabel: String,
         spokenYes: [String] = [], sessionID: String? = nil, expiresAt: Date? = nil, maps: PresentedMapsTarget? = nil,
         room: PresentedRoom? = nil, link: PresentedLink? = nil, computer: PresentedComputer? = nil,
         profile: String = "") {
        self.id = id
        self.title = title
        self.preview = preview
        self.actionLabel = actionLabel
        self.spokenYes = spokenYes
        self.sessionID = sessionID
        self.expiresAt = expiresAt
        self.maps = maps
        self.room = room
        self.link = link
        self.computer = computer
        self.profile = profile
    }

    /// A room's or a Link's ask: answered with Share, Say instead or Don't
    /// share, never Edit in a chat.
    var isAsk: Bool { room != nil || link != nil }

    /// Whether it has something to confirm: a Link's question doesn't.
    var canConfirm: Bool { link?.share ?? true }

    /// The same confirmation: its id from the same profile of the same
    /// dashboard.
    func isSame(as other: PresentedConfirm) -> Bool {
        id == other.id && PresentedScreensSync.sameProfile(profile, other.profile) && farDashboard == other.farDashboard
    }

    /// Its panel's identity: the dashboard, the profile and the id, so a
    /// panel's typed text and timer never carry over to another profile's
    /// (or another dashboard's) of the same id.
    var panelKey: String { Self.panelKey(id: id, profile: profile, far: farDashboard) }

    static func panelKey(id: String, profile: String, far: UUID?) -> String {
        let key = "\(profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(id)"
        return far.map { "\($0.uuidString)|\(key)" } ?? key
    }

    init?(json: Any) {
        guard let entry = json as? [String: Any],
              let id = entry["id"] as? String, !id.isEmpty,
              let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        else { return nil }
        let label = (entry["action_label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let session = (entry["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let expires = (entry["expires_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
        self.init(
            id: id,
            title: String(title.prefix(120)),
            preview: String((entry["preview"] as? String ?? "").prefix(4_000)),
            actionLabel: label.isEmpty ? AppLocalization.string("Confirm", table: .chat) : String(label.prefix(32)),
            spokenYes: (entry["spoken_yes"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(5)
                .map { String($0.prefix(40)) },
            sessionID: session,
            expiresAt: expires,
            maps: PresentedMapsTarget(json: entry["maps"]),
            room: PresentedRoom(json: entry["room"]),
            link: PresentedLink(json: entry["link"]),
            computer: PresentedComputer(json: entry["pc"])
        )
    }

    func isExpired(at now: Date = Date()) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    /// Whether the user's own words confirm it: a plain yes, or one of the
    /// phrases Hermes gave said on its own ("send it", "yes, send it").
    /// Never a question, never a phrase buried in a longer request.
    /// `bareYes` false takes only its phrases: Classic voice never says a
    /// Link's ask aloud, so a plain yes may have meant something else.
    func isConfirmed(by words: String, bareYes: Bool = true) -> Bool {
        // Nothing to Share: no yes confirms it.
        guard canConfirm else { return false }
        if bareYes, VoiceCallDecisionOutcome.isYes(words) { return true }
        guard !words.contains("?"), !words.contains("？") else { return false }
        // What a refusal is, the handset decides, not Hermes: whatever
        // phrases it put in spoken_yes, the user's "no", "cancel" or
        // "wait" in any shipped language, anywhere in their words ("send
        // it, no wait", "absolutely not", "我不想发"), never confirms.
        // "No problem" still does: the handset's own check above
        // classifies it as a yes.
        if VoiceThreadRouting.containsRefusal(words) { return false }
        let said = Self.words(in: words)
        guard !said.isEmpty else { return false }
        return spokenYes.contains { phrase in
            let wanted = Self.words(in: phrase)
            guard !wanted.isEmpty else { return false }
            if said == wanted { return true }
            // "Yes, send it" / "send it please": the phrase with a yes word
            // around it, nothing else.
            guard said.count <= wanted.count + 2, let start = Self.range(of: wanted, in: said) else { return false }
            let extra = Array(said[..<start]) + Array(said[(start + wanted.count)...])
            // A lead word in any language the call's own yes check knows.
            return extra.allSatisfy { Self.yesLeads.contains($0) || VoiceCallDecisionOutcome.isYes($0) }
        }
    }

    /// GPT-Live's spoken answer, read from the user's own finished words as
    /// the call's tool reads them: confirmed on their yes, declined on their
    /// no, nil when they answer neither (issue 4605). Its delegations may
    /// carry no text, and on Codex's GA endpoint no marker, so Conduit takes
    /// the answer itself rather than wait for a tool call that can't come.
    func spokenAnswer(_ words: String) -> PresentedConfirmOutcome? {
        // Room work takes only its phrase ("start it"), never a bare yes.
        let bareYes = room?.work != true
        if isConfirmed(by: words, bareYes: bareYes) { return .confirmed }
        // Its own phrase, then a no ("send it, no wait"): the words take
        // the yes back or correct it, and an unclear answer leaves the
        // panel for a tap.
        if isDeclined(by: words), !opensWithSpokenYes(words, bareYes: bareYes) { return .declined }
        return nil
    }

    /// The words `isConfirmed` lets stand around a phrase ("yes, send it",
    /// "send it please").
    private static let yesLeads: Set<String> = ["yes", "yeah", "yep", "ok", "okay", "sure", "please"]

    /// Whether the words begin with one of its spoken-yes phrases, after
    /// any yes or please-style opener ("yes, send it, no wait"). A phrase
    /// counts only on a panel that can confirm, as `isConfirmed` asks, and
    /// only when it is a bare yes ("pas de problème") where those confirm,
    /// or a phrase with no refusal in it. A listed phrase written as a
    /// question ("send it?") never counts here, which is this check's own
    /// rule: `isConfirmed` drops the "?" and takes "send it" alone. So on
    /// a Link question, or with a listed "send it?", a no after it declines
    /// as a plain no does (issue 4663).
    private func opensWithSpokenYes(_ words: String, bareYes: Bool) -> Bool {
        guard canConfirm else { return false }
        let said = Self.words(in: words)
        // The phrase may itself begin with a yes word ("go ahead"), so it
        // is tried at the start and after each leading yes word.
        var starts = [0]
        for (index, word) in said.enumerated() {
            guard Self.yesLeads.contains(word) || VoiceCallDecisionOutcome.isYes(word) else { break }
            starts.append(index + 1)
        }
        // A phrase Hermes listed that is itself a refusal ("no") is no yes.
        return spokenYes.contains { phrase in
            let wanted = Self.words(in: phrase)
            let asks = phrase.contains("?") || phrase.contains("？")
            let confirmsAlone = !asks && ((bareYes && VoiceCallDecisionOutcome.isYes(phrase))
                || !VoiceThreadRouting.containsRefusal(phrase))
            return !wanted.isEmpty && confirmsAlone
                && starts.contains { said[$0...].starts(with: wanted) }
        }
    }

    /// Whether the user's own words turn it down: an answer led by a no, a
    /// cancel, a don't or a wait, as the handset reads one in any shipped
    /// language ("no", "don't send it", "not now", "我不想发"), or a
    /// refusal said with its verb ("decline it"). Never a question, a yes
    /// with more words ("yes, no problem"), not knowing, or a no somewhere
    /// inside other words ("I have no problem with that"): the model's
    /// judgment, or something it read, can't answer for the user, and
    /// anything unclear leaves the panel for their tap.
    func isDeclined(by words: String) -> Bool {
        // A question ("can't we wait?") asks; it doesn't answer.
        guard !words.contains("?"), !words.contains("？"), !VoiceCallDecisionOutcome.isYes(words) else { return false }
        // A no in its own clause before a refusal ("不，拒绝", "いや、断る")
        // isn't the refusal's not.
        if let rest = Self.afterCJKNo(words), isDeclined(by: rest) { return true }
        // A Chinese or Japanese question ends a clause in its marker
        // ("取消吗", "取消吗，谢谢").
        let clauseEnds = words.components(separatedBy: CharacterSet(charactersIn: ",;:—–，；：、.!。！\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) }
        guard !clauseEnds.contains(where: { clause in Self.cjkQuestionEnds.contains { clause.hasSuffix($0) } }),
              !Self.cjkAskPairs.contains(where: { words.contains($0) }) else { return false }
        // Not knowing isn't a no ("no idea", "not sure").
        let folded = words.lowercased().replacingOccurrences(of: "’", with: "'")
        guard !Self.unsure.contains(where: { folded.contains($0) }) else { return false }
        let said = Self.words(in: words)
        guard !Self.unsureWords.contains(where: { Self.range(of: $0, in: said) != nil }),
              !Self.cjkUnsure.contains(where: { words.contains($0) }) else { return false }
        // Asked not to refuse ("don't decline it", "don't cancel the
        // email", "不要取消") isn't a no.
        guard !VoiceThreadRouting.negatesRefusalVerb(words), !Self.negatesActionNo(said, in: words),
              !Self.cjkNegatedCancels.contains(where: { words.contains($0) }) else { return false }
        switch VoiceThreadRouting.heldRequestAnswer(words) {
        // A no with a change after it ("no, make it for Alex", "never mind,
        // make it Wednesday") asks for the change, which the panel's edit
        // takes. A no on its own, or one said with its action ("don't
        // share", "cancel the email"), declines.
        case .no(let change):
            // A yes after the no ("no, send it", "no, go ahead") contradicts
            // it: the tap decides.
            guard !Self.laterClauseSaysYes(words) else { return false }
            return change == nil
                || (Self.isCJKSendRefusal(words) && Self.isOneClause(words))
                || (((Self.opens(said, with: Self.actionNos) && (!Self.ledByBareNo(said) || Self.saysOneBareNo(said, words)))
                    || (Self.opens(said, with: Self.refusalLeads) && Self.saysOneBareNo(said, words)
                        && VoiceThreadRouting.containsRefusalVerb(words)))
                    && Self.isOneClause(words))
        // A wait holds; it doesn't refuse ("hold on", "wait, I'm not
        // ready"). "Not now" does, and a not yet with a change in it ("wait,
        // make it Wednesday") asks for that change, not a no.
        case .notYet(let change):
            return change == nil
                && !Self.laterClauseSaysYes(words)
                && (VoiceThreadRouting.containsNegation(words) || Self.cjkNotYet.contains(where: { words.contains($0) }))
                && !Self.opens(said, with: Self.neutralWaits)
        case .yes: return false
        // A refusal verb ("decline it") or a not on the send itself
        // ("我不想发", "送らないで") declines, unless a change follows it
        // ("I refuse, send it to Bob instead").
        case .other:
            return (VoiceThreadRouting.containsRefusalVerb(words) || Self.isCJKSendRefusal(words)) && Self.isOneClause(words)
        }
    }

    /// A not on the send and no other not: "我没有说不发" (I didn't say
    /// not to send) denies the refusal.
    private static func isCJKSendRefusal(_ words: String) -> Bool {
        guard let phrase = cjkSendRefusals.first(where: { words.contains($0) }),
              let range = words.range(of: phrase) else { return false }
        // A Chinese send verb ends its word: "不用发愁" (no need to worry)
        // isn't about sending.
        if let last = phrase.last, "发發送".contains(last), let next = words[range.upperBound...].first,
           next.isLetter, !cjkSendFollowers.contains(next) {
            return false
        }
        let rest = words.replacingOccurrences(of: phrase, with: " ")
        return !cjkNots.contains(where: { rest.contains($0) })
    }

    /// What may follow a Chinese send verb and keep it about sending
    /// ("不要发了", "别发给他", "不要发短信").
    private static let cjkSendFollowers: Set<Character> = ["了", "吧", "啊", "呀", "啦", "嘛", "给", "給", "到", "出", "过", "過", "这", "這", "那", "邮", "郵", "消", "信", "送", "短", "微", "电", "電", "文", "照", "图", "圖", "链", "鏈", "语", "語", "它", "个", "個", "条", "條", "封", "帖"]

    /// Chinese, Japanese and Korean nots.
    private static let cjkNots = ["不", "没", "沒", "别", "別", "ない", "ません", "않", "못", "마", "말"]

    /// The marks that end a Chinese, Japanese or Korean question.
    private static let cjkQuestionEnds = ["吗", "嗎", "么", "麼", "呢", "か", "かな", "까", "까요", "나요"]
    /// A Chinese question asked by saying both ("要不要发", "是不是取消").
    private static let cjkAskPairs = [
        "要不要", "是不是", "发不发", "發不發", "送不送", "可不可以", "能不能", "行不行", "好不好", "用不用", "需不需要",
    ]
    /// A not on sending, in Chinese, Japanese or Korean.
    private static let cjkSendRefusals = [
        "不想发", "不想發", "不想送", "不用发", "不用發", "不用送", "不要发", "不要發", "不要送", "别发", "別發", "别送", "別送", "不发", "不發",
        "送らないで", "送信しないで", "보내지 마", "보내지마", "보내지 말",
    ]

    /// Led by a no but not one: a hit only keeps the panel up for the tap.
    private static let unsure = ["not sure", "no idea", "no clue", "no problem", "no worries", "no rush",
        "don't know", "dont know", "do not know", "don't remember", "dont remember", "do not remember", "can't remember",
        "can't say", "cannot say"]
    /// Not knowing in the other shipped languages, as whole words.
    private static let unsureWords: [[String]] = [
        "no sé", "no lo sé", "ni idea", "não sei", "nao sei", "não faço ideia", "je ne sais pas", "je sais pas",
        "aucune idée", "ich weiß nicht", "weiß nicht", "weiss nicht", "keine ahnung", "non lo so", "non so",
        "nessuna idea", "nie wiem", "не знаю", "понятия не имею", "bilmiyorum", "emin değilim", "tidak tahu",
        "tak tahu", "nggak tahu", "gak tahu", "tidak yakin",
    ].map { words(in: $0) }
    /// Whether the answer, past the words the handset skips before its lead
    /// ("well", "oh", "um"), opens with one of the phrases. A Chinese,
    /// Japanese or Korean phrase may run into the next words.
    private static func opens(_ said: [String], with phrases: [[String]]) -> Bool {
        let skipped = VoiceThreadRouting.answerJoiners.map { words(in: $0) }
        var rest = said[...]
        while let first = rest.first {
            if VoiceThreadRouting.fillers.contains(first) || leadingSkips.contains(first) || politeWords.contains(first) {
                rest = rest.dropFirst()
            } else if let joiner = skipped.first(where: { !$0.isEmpty && rest.starts(with: $0) }) {
                rest = rest.dropFirst(joiner.count)
            } else {
                break
            }
        }
        return phrases.contains { phrase in
            guard let lead = phrase.first else { return false }
            if phrase.count == 1, let scalar = lead.unicodeScalars.first, scalar.value >= 0x2E80 {
                return rest.first?.hasPrefix(lead) == true
            }
            return rest.starts(with: phrase)
        }
    }

    /// Whether the words say one thing: a second clause after a no that
    /// names its action ("don't send it to Alex; send it to Bob") is a
    /// change, not a no.
    private static func isOneClause(_ text: String) -> Bool {
        let breaks = CharacterSet(charactersIn: ",;:—–，；：、.!。！\n")
        // A polite ending ("…, please", "…, thanks") or a bare no before
        // the action ("no, cancel the email") isn't a second clause, but
        // any other is, short ones too ("don't send it, send it to Bob").
        // A joiner said without the comma ("… and send it to Bob") starts
        // one too.
        let clauses = text.unicodeScalars.split(whereSeparator: { breaks.contains($0) })
            .map { words(in: String(String.UnicodeScalarView($0))) }
            .flatMap { $0.split(whereSeparator: { clauseJoiners.contains($0) }).map(Array.init) }
            .filter { clause in !clause.isEmpty && !clause.allSatisfy { politeWords.contains($0) || leadingSkips.contains($0) } }
        return clauses.count <= 1
    }

    /// Thanks and please in the shipped languages: a clause of only these
    /// adds nothing.
    private static let politeWords: Set<String> = [
        "please", "pls", "thanks", "thank", "you", "thx", "cheers", "bitte", "danke", "schön", "por", "favor", "gracias",
        "s", "il", "vous", "plaît", "merci", "per", "favore", "grazie", "obrigado", "obrigada", "пожалуйста", "спасибо",
        "proszę", "dziękuję", "dzięki", "lütfen", "teşekkürler", "sağol", "tolong", "terima", "kasih", "makasih",
        "谢谢", "謝謝", "请", "請", "お願いします", "ありがとう", "부탁해요", "감사합니다", "고마워",
    ]

    /// Said before a no that names its action, and skipped to find it
    /// ("please cancel the email", "no, cancel the email").
    private static let leadingSkips: Set<String> = [
        "please", "pls", "bitte", "no", "nope", "nah", "nein", "non", "não", "nao", "nie", "нет", "hayır", "tidak",
    ]

    private static let clauseJoiners: Set<String> = [
        "and", "then", "but", "instead", "und", "dann", "aber", "stattdessen", "y", "pero", "luego", "et", "mais", "puis",
        "e", "ma", "poi", "и", "а", "но", "потом", "ale", "potem", "ve", "ama", "sonra", "dan", "tapi", "lalu",
    ]

    /// A no that names its action: what follows it is what's turned down.
    private static let actionNos: [[String]] = [
        "don't", "dont", "do not", "nicht", "cancel", "stop", "abort", "drop", "scrap", "skip", "ditch", "abbrechen", "storniere", "cancela", "cancelar",
        "annule", "annuler", "annulez", "anula", "anular", "annulla", "отмени", "отменить", "anuluj", "iptal",
        "batalkan", "batal", "取消", "キャンセル", "취소",
    ].map { words(in: $0) }

    /// Whether a clause after the first says yes ("no, send it"), or the
    /// words after a no do when the transcript dropped the comma ("no send
    /// it", "no wait go ahead").
    private static func laterClauseSaysYes(_ text: String) -> Bool {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: ",;:—–，；：、.!。！\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // A thanks or please isn't a yes here ("no, thanks").
        func saysYes(_ clause: String) -> Bool {
            !words(in: clause).allSatisfy { politeWords.contains($0) } && VoiceCallDecisionOutcome.isYes(clause)
        }
        if let first = clauses.first {
            // A filler before the no ("um no do it") is skipped too.
            let said = words(in: first).drop(while: { VoiceThreadRouting.fillers.contains($0) })
            let rest = said.drop(while: { bareNos.contains($0) || VoiceThreadRouting.fillers.contains($0) || noTurnArounds.contains($0) })
            // "No don't send it" and "no do not send it" stay a decline;
            // "no do it" is "no, do it" without the comma (issue 2057).
            if bareNos.contains(said.first ?? ""), let next = rest.first,
               !["don", "dont", "not", "never", "nicht"].contains(next),
               !(next == "do" && rest.dropFirst().first == "not"),
               saysYes(rest.joined(separator: " ")) { return true }
        }
        return clauses.dropFirst().contains(where: saysYes)
    }

    /// Words between a no and the yes that takes it back ("no wait, send it").
    private static let noTurnArounds: Set<String> = ["wait", "actually", "oh", "sorry", "warte", "espera", "attends", "aspetta", "espere", "подожди", "czekaj", "bekle", "tunggu"]

    /// The answer after a Chinese, Japanese or Korean no in its own clause
    /// ("不，拒绝", "いや、断る"), where that no isn't the not of the verb.
    private static func afterCJKNo(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only a mark sets the no apart: "不要 拒绝" is one "don't refuse".
        for no in ["不", "不不", "いや", "いいえ", "아니", "아니요", "아뇨"] {
            for mark in ["，", ",", "、", "。"] where trimmed.hasPrefix(no + mark) {
                let rest = String(trimmed.dropFirst(no.count + mark.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return rest.isEmpty ? nil : rest
            }
        }
        return nil
    }

    /// Whether a not comes right before a cancel ("don't cancel", "nicht
    /// abbrechen"), or a German nicht after it in the same clause
    /// ("Storniere es nicht"): the user turned the cancel down, not the
    /// request.
    private static func negatesActionNo(_ said: [String], in text: String) -> Bool {
        let nots: Set<String> = ["t", "not", "dont", "nicht", "never"]
        let cancels = Set(actionNos.filter { $0.count == 1 }.map { $0[0] }).subtracting(nots)
        if zip(said, said.dropFirst()).contains(where: { nots.contains($0) && cancels.contains($1) }) { return true }
        return text.components(separatedBy: CharacterSet(charactersIn: ",;:—–，；：、.!。！\n")).contains { clause in
            let clauseWords = words(in: clause)
            guard let cancel = clauseWords.firstIndex(where: { cancels.contains($0) }) else { return false }
            return clauseWords[(cancel + 1)...].contains("nicht")
        }
    }

    private static let cjkNegatedCancels = [
        "不要取消", "别取消", "別取消", "不取消", "不用取消", "キャンセルしないで", "キャンセルしない", "취소하지",
    ]

    /// Whether the answer opens with a bare no, which may be the next
    /// verb's not ("no cancelar el envío") rather than an answer.
    private static func ledByBareNo(_ said: [String]) -> Bool {
        guard let first = said.first(where: { !VoiceThreadRouting.fillers.contains($0) }) else { return false }
        return bareNos.contains(first)
    }

    /// A no said on its own and only once: a second one is the verb's not
    /// ("no, no lo rechazo", I don't reject it).
    private static func saysOneBareNo(_ said: [String], _ text: String) -> Bool {
        noStandsAlone(text) && said.filter { bareNos.contains($0) }.count <= 1
    }

    private static let bareNos: Set<String> = ["no", "nope", "nah", "nein", "non", "não", "nao", "nie", "нет", "hayır", "tidak"]

    /// Whether the no before a refusal is a clause of its own ("no, lo
    /// rechazo"), not the verb's not ("no lo rechazo", I don't reject it).
    private static func noStandsAlone(_ text: String) -> Bool {
        let breaks = CharacterSet(charactersIn: ",;:—–，；：、.!。！\n")
        guard let first = text.unicodeScalars.split(whereSeparator: { breaks.contains($0) })
            .map({ words(in: String(String.UnicodeScalarView($0))) })
            .first(where: { !$0.isEmpty }) else { return false }
        return first.allSatisfy { leadingSkips.contains($0) || politeWords.contains($0) || VoiceThreadRouting.fillers.contains($0) }
    }

    /// The user's own refusal after a no ("no, I refuse", "no, decline
    /// it"), not someone else's ("no, Alex declined it").
    private static let refusalLeads: [[String]] = [
        "decline", "refuse", "reject", "deny", "veto", "i refuse", "i decline", "i reject", "i deny",
        "ablehnen", "lehne", "ich lehne", "rechaza", "rechazo", "recházalo", "lo rechazo", "la rechazo", "je refuse", "je le refuse", "je la refuse", "rejette", "refusez",
        "rifiuta", "rifiuto", "lo rifiuto", "la rifiuto", "rejeita", "recuso", "eu recuso", "recusa", "отклони", "отклоните", "отказываюсь", "я отказываюсь",
        "odrzuć", "odmawiam", "reddet", "reddediyorum", "tolak", "saya menolak", "拒绝", "拒絕", "拒否", "断る", "断って", "お断り",
    ].map { words(in: $0) }

    /// The handset's not-yet leads with no not in them: a wait.
    private static let neutralWaits: [[String]] = (VoiceThreadRouting.answerNotYetLeads + VoiceThreadRouting.cjkAnswerNotYetLeads)
        .filter { lead in !VoiceThreadRouting.containsNegation(lead) && !cjkNotYet.contains(where: { lead.contains($0) }) }
        .map { words(in: $0) }

    /// A not yet whose not sits inside it ("先不", "还没", "先别", "まだ", "아직").
    private static let cjkNotYet = ["不", "没", "沒", "别", "別", "まだ", "아직"]
    private static let cjkUnsure = ["不知道", "不确定", "不確定", "わからない", "分からない", "わかりません", "分かりません", "모르겠", "몰라"]

    private static func words(in text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func range(of needle: [String], in haystack: [String]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        for start in 0...(haystack.count - needle.count) where Array(haystack[start..<(start + needle.count)]) == needle {
            return start
        }
        return nil
    }
}

/// How the user answered a confirmation.
enum PresentedConfirmOutcome: String {
    case confirmed
    case declined
    /// The user wants to change it first; they say or type what.
    case edit
    /// Run on this computer's Allow Once: a confirm for that one action
    /// (`scope` "once"), never the chat.
    case allowOnce = "once"
}

enum PresentedConfirmAnswerSource: String {
    case tap
    case voice
    /// Conduit opened Apple Maps for a Go confirmation itself: the user was
    /// in that chat with Conduit open.
    case auto
}

/// Keeps the confirmations Hermes is waiting on in step with the host's
/// `present/exchange` route: answers go up, what still waits comes down.
@MainActor
final class PresentedScreensSync: ObservableObject {
    static let path = "/api/plugins/conduit_push/present/exchange"
    static let capability = "present-v1"
    /// What this Conduit does with a confirmation beyond showing it, told to
    /// the host in each exchange. "show-cards": it shows the cards
    /// `conduit_show` puts on a voice call's screen. "chat-cards": it draws
    /// conduit_show's map and place cards in a chat, so the host offers the
    /// tool there too. "info-cards": it also draws stats, charts, forecasts,
    /// comparisons and steps (plugin 0.46+). "media-cards": photos, videos,
    /// audio and contacts; "live-cards": statuses and cards kept up to date
    /// under a live name (plugin 0.47+); "text-drafts": Send text for a
    /// contact card's message (plugin 0.67+), and "email-texts" to someone
    /// with only an email, over iMessage (plugin 0.176+); "board-cards": tables,
    /// timelines, checklists, lists, progress and callouts, up to 12 cards
    /// as a stack or tabs, and follow-ups (plugin 0.128+); "room-boards": a
    /// group room's boards under its agents' messages (plugin 0.129+);
    /// "diff-cards": changes line by line (plugin 0.133+); "composed-cards":
    /// cards Hermes builds itself, and buttons and fields on any card
    /// (plugin 0.140+). "review-cards": options to look at and mark, a
    /// quick pick or a review in rounds (plugin 0.147+). "room-asks": a
    /// room's asks, answered with Share, Say instead (with the words) or
    /// Don't share (plugin 0.118+, Linked Rooms). "link-asks": a linked
    /// person's Hermes' asks, the same way, with Share only when there's an
    /// answer to share (plugin 0.120+). "room-work": a room's ask to start
    /// work for it (Run work), answered Start, Change it (with what to do
    /// instead) or Don't start (plugin 0.137+). "pulse-looks": Pulse
    /// cards drawn from their picks, a conduit_show card body among them
    /// (plugin 0.150+); "pulse-more-shapes": their number, waiting and
    /// found shapes too (plugin 0.162+). "placed-boards": a board drawn
    /// where the reply holds its ::conduit-board line, and left out of its
    /// conduit_show row (plugin 0.196+, issue 3215). "reply-html": HTML a
    /// reply writes draws, a page in a card and a few tags as text, so
    /// Hermes hears it may use it where no card fits (plugin 0.199+,
    /// ReplyHTML). "pc-asks": a computer's ask (Control from Hermes),
    /// answered Allow or Don't Allow (plugin 0.205+). "run-asks": Run on
    /// this computer's ask, kept by Conduit for desktop, answered Allow Once,
    /// Allow in This Chat or Don't Allow (notifier#1958). "pulse-added": the
    /// line ending a reply whose turn added to Pulse, ::conduit-pulse, is
    /// drawn in the user's language (plugin 0.245+, issue 4193). "local-card-media":
    /// media and composed cards draw gateway-local MEDIA: images through
    /// /api/media with path and mtime caching (issue 4701). "live-card-frames":
    /// live media and composed cards carry a bounded ring of recent local
    /// screenshot frames for scrubbing past frames (issue 4701 follow-up).
    /// "pulse-prep": a calendar entry's card draws its prep lines (notifier#1680).
    /// "card-code": a composed card's state, code, binds and run buttons run
    /// on the device (CardProgram); until every Conduit says so, the host
    /// sends cards without them (card_schema.without_code). "ui-cards": a
    /// card a reply writes as a `ui` block is drawn there (ReplyCards), so
    /// Hermes hears it may write one. "card-pictures": a card's picture the
    /// host is still finding is waited for (CardPictureWait). "card-data": a
    /// value a tool's answer gives a card is never set back to one saved
    /// before (CardProgram.start's `filled`). "card-pages": a reply's card
    /// can be kept, and a page that is one opens as it (KeptCards).
    /// "card-charts": charts and tables inside a composed card, and every
    /// chart kind (RichChartView).
    static let features = ["maps-navigate", "show-cards", "chat-cards", "info-cards", "media-cards", "live-cards",
                           "text-drafts", "email-texts", "board-cards", "room-boards", "diff-cards", "composed-cards", "review-cards", "room-asks", "link-asks",
                           "room-work", "pulse-looks", "pulse-more-shapes", "placed-boards", "reply-html", "pc-asks", "run-asks", "pulse-added", "local-card-media", "live-card-frames",
                           "pulse-prep", "card-code", "ui-cards", "card-pictures", "card-data", "card-pages", "card-charts"]
    /// The longest Say instead the host keeps.
    static let maxEditText = 2_000
    /// Card ids remembered as seen, so a card is shown at most once.
    private static let maxSeenCards = 200
    private static let resultsKey = "conduit.presentedScreens.results.v1"
    private static let maxResults = 40

    typealias Request = @MainActor (_ path: String, _ body: [String: Any]) async throws -> [String: Any]

    /// Waiting confirmations for the dashboard in use, every profile's
    /// (issue 4547: a confirmation from a bot other than the one on screen
    /// was never fetched), oldest first, each marked with its profile. The
    /// one on screen is the first.
    @Published private(set) var prompts: [PresentedConfirm] = []

    private let defaults: UserDefaults
    /// The dashboard whose confirmations these are: its id, or its URL.
    private var dashboard: String?
    /// The dashboards' profiles (by scope) with an exchange on its way, and
    /// those asked for again meanwhile: another dashboard's round for the
    /// same profile runs on its own.
    private var syncing: Set<String> = []
    private var syncAgain: Set<String> = []
    /// Each scope's newest caller's request, so a coalesced round uses the
    /// current host rather than the first caller's.
    private var latest: [String: Pending] = [:]
    private struct Pending {
        let installationID: String
        let takesCards: @MainActor () -> Bool
        let isCurrent: @MainActor () -> Bool
        let request: Request
    }
    /// The user's last turn in the call when each confirmation appeared:
    /// words from before it was on screen can't confirm it.
    private(set) var userTurnWhenShown: [String: UUID] = [:]
    /// Confirmations answered from their notification, by panelKey: an
    /// exchange already on its way still lists them.
    private var dropped: Set<String> = []
    /// The one whose notification was tapped, by panelKey, until it's listed.
    private var wanted: String?
    /// New cards from Hermes, as each exchange brings them.
    var onCards: (@MainActor (_ cards: [PresentedCard]) -> Void)?
    /// What a profile still waits on, as each exchange lists it, and when it
    /// was asked: a confirmation's notification goes once it's answered.
    var onWaiting: (@MainActor (_ dashboard: String, _ profile: String, _ ids: Set<String>, _ askedAt: Date) -> Void)?
    /// The profile whose cards are handed on: the one voice runs on. Cards
    /// are for a call's screen, so another profile's are never shown.
    private var cardsProfile: String?
    /// Cards already handed on, oldest first. Nil until the first exchange
    /// with this host and profile, which only notes what's there: those
    /// cards were for a conversation before this app's.
    private var seenCardIDs: [String]?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The confirmation to show now.
    var current: PresentedConfirm? {
        prompts.first { !$0.isExpired() }
    }

    /// What waits from `profile` alone, for a call on that profile: another
    /// bot's confirmation is answered on its panel, never through a call
    /// with this one, whose model would hear what it says. The dashboard on
    /// screen's alone: another combined dashboard's waits on its panel too.
    func prompts(from profile: String) -> [PresentedConfirm] {
        prompts.filter { $0.farDashboard == nil && Self.sameProfile($0.profile, profile) && !$0.isExpired() }
    }

    nonisolated static func sameProfile(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// Where a profile's unsent answers are kept: the dashboard and the
    /// profile, as before confirmations were read from every profile.
    nonisolated static func scope(dashboard: String, profile: String) -> String {
        "\(dashboard)|\(profile)"
    }

    /// Exchanges with one of the dashboard's profiles. `takesCards`: this is
    /// the profile voice runs on, whose conduit_show cards are handed on,
    /// asked as the answer lands (a switch meanwhile may start a call on
    /// another).
    /// `far`: another combined dashboard kept connected, `dashboard` its id:
    /// its confirmations are kept beside the screen's, marked with it, and
    /// none of its cards are handed on (they're for a call's screen, which
    /// shows the dashboard on screen's).
    func sync(dashboard: String, profile: String, installationID: String, far: UUID? = nil,
              takesCards: @escaping @MainActor () -> Bool = { true },
              isCurrent: @escaping @MainActor () -> Bool = { true }, request: @escaping Request) async {
        if far == nil, self.dashboard != dashboard {
            // Another host: its confirmations aren't this one's.
            self.dashboard = dashboard
            prompts = []
            userTurnWhenShown = [:]
            cardsProfile = nil
            seenCardIDs = nil
        }
        let key = Self.scope(dashboard: dashboard, profile: profile)
        latest[key] = Pending(installationID: installationID, takesCards: takesCards,
                              isCurrent: isCurrent, request: request)
        if syncing.contains(key) {
            syncAgain.insert(key)
            return
        }
        syncing.insert(key)
        // The request holds the dashboard bridge: not kept past the sync.
        defer { syncing.remove(key); latest[key] = nil }
        // Every round answers a call that came meanwhile (an answer to send,
        // a tool that finished), and that call has already returned: none is
        // dropped. Rounds never ask for more themselves, so this ends.
        repeat {
            syncAgain.remove(key)
            guard far != nil || self.dashboard == dashboard, let next = latest[key] else { return }
            await syncOnce(dashboard: dashboard, profile: profile, far: far, installationID: next.installationID,
                           takesCards: next.takesCards, isCurrent: next.isCurrent, request: next.request)
        } while syncAgain.contains(key)
    }

    /// Notes the user's last call turn as a confirmation goes on screen.
    func noteShown(_ prompt: PresentedConfirm, userTurn: UUID?) {
        guard userTurnWhenShown[prompt.panelKey] == nil, let userTurn else { return }
        userTurnWhenShown[prompt.panelKey] = userTurn
    }

    /// A call turn split by the model's words was folded into its first
    /// entry: a panel noted against a later piece showed during that turn.
    func userTurnFolded(_ pieces: [UUID], into kept: UUID) {
        let folded = Set(pieces)
        for (key, turn) in userTurnWhenShown where folded.contains(turn) { userTurnWhenShown[key] = kept }
    }

    private func syncOnce(dashboard: String, profile: String, far: UUID?, installationID: String,
                          takesCards: @MainActor () -> Bool,
                          isCurrent: @MainActor () -> Bool, request: Request) async {
        let scope = Self.scope(dashboard: dashboard, profile: profile)
        let answers = results(for: scope)
        let askedAt = Date()
        let body: [String: Any] = [
            "installation_id": installationID,
            "device": UIDevice.current.name,
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "results": answers,
            "features": Self.features,
        ]
        let response: [String: Any]
        do {
            response = try await request(DashboardPath.withProfile(Self.path, profile: profile), body)
        } catch {
            return
        }
        guard response["ok"] as? Bool == true, isCurrent(), far != nil || self.dashboard == dashboard else { return }
        let sentIDs = Set(answers.compactMap { $0["id"] as? String })
        setResults(results(for: scope).filter { !sentIDs.contains($0["id"] as? String ?? "") }, for: scope)
        // Answered here, still listed there until the answer lands: not again.
        let answered = Set(results(for: scope).compactMap { $0["id"] as? String }).union(sentIDs)
        let waiting = (response["prompts"] as? [Any] ?? [])
            .compactMap(PresentedConfirm.init(json:))
            .filter { !$0.isExpired() }
        // An answer kept to send again leaves its notification: Hermes still waits.
        onWaiting?(dashboard, profile, Set(waiting.map(\.id)), askedAt)
        let listed = waiting
            .filter { !answered.contains($0.id) }
            .map { prompt -> PresentedConfirm in
                var prompt = prompt
                prompt.profile = profile
                prompt.farDashboard = far
                return prompt
            }
            .filter { !dropped.contains($0.panelKey) }
        // This profile's list replaces its own, in place, so the one on
        // screen stays first; the other profiles' stay as they were.
        // A prompt is its profile's id: another profile's with the same id
        // is another confirmation.
        // Another dashboard's of the same profile are its own.
        let ours = { (prompt: PresentedConfirm) in Self.sameProfile(prompt.profile, profile) && prompt.farDashboard == far }
        let listedIDs = Set(listed.map(\.id))
        var kept = prompts.filter { !ours($0) || listedIDs.contains($0.id) }
        kept = kept.map { prompt in
            guard ours(prompt) else { return prompt }
            return listed.first { $0.id == prompt.id } ?? prompt
        }
        let keptIDs = Set(kept.filter(ours).map(\.id))
        prompts = kept + listed.filter { !keptIDs.contains($0.id) }
        showWanted()
        let stillListed = Set(prompts.map(\.panelKey))
        userTurnWhenShown = userTurnWhenShown.filter { stillListed.contains($0.key) }
        if far == nil, takesCards() { takeCards(response["cards"], profile: profile) }
    }

    private func takeCards(_ json: Any?, profile: String) {
        if cardsProfile.map({ !Self.sameProfile($0, profile) }) ?? true {
            // Another profile's cards were for its own conversations.
            cardsProfile = profile
            seenCardIDs = nil
        }
        let cards = (json as? [Any] ?? []).compactMap(PresentedCard.init(json:))
        guard let seen = seenCardIDs else {
            seenCardIDs = cards.map(\.id)
            return
        }
        let fresh = cards.filter { !seen.contains($0.id) }
        guard !fresh.isEmpty else { return }
        seenCardIDs = Array((seen + fresh.map(\.id)).suffix(Self.maxSeenCards))
        onCards?(fresh)
    }

    /// Records the user's answer and takes the confirmation off screen; the
    /// next sync of its profile reports it.
    /// `editText` is a room's ask's Say instead: what the agent says there.
    func answer(_ prompt: PresentedConfirm, outcome: PresentedConfirmOutcome, via source: PresentedConfirmAnswerSource,
                editText: String? = nil) {
        // The first answer wins: a second tap lands on a panel already gone.
        guard let dashboard = prompt.farDashboard?.uuidString ?? dashboard,
              prompts.contains(where: { $0.isSame(as: prompt) }) else { return }
        // Nothing to confirm (a Link's question): never sent as a Share.
        if outcome == .confirmed, !prompt.canConfirm { return }
        // Allow Once answers only Run on this computer's ask.
        if outcome == .allowOnce, prompt.computer?.run != true { return }
        // A yes said out loud lets in this one action: the chat-wide Allow is
        // a tap on the button that says so, never a word that doesn't.
        let sent: PresentedConfirmOutcome = source == .voice && outcome == .confirmed && prompt.computer?.run == true
            ? .allowOnce : outcome
        prompts.removeAll { $0.isSame(as: prompt) }
        let scope = Self.scope(dashboard: dashboard, profile: prompt.profile)
        var list = results(for: scope).filter { ($0["id"] as? String) != prompt.id }
        var result: [String: Any] = ["id": prompt.id, "outcome": sent == .allowOnce ? "confirmed" : sent.rawValue,
                                     "via": source.rawValue]
        if sent == .allowOnce { result["scope"] = "once" }
        if outcome == .edit, let text = editText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            result["edit_text"] = String(text.prefix(Self.maxEditText))
        }
        list.append(result)
        setResults(Array(list.suffix(Self.maxResults)), for: scope)
    }

    /// A confirmation answered from its notification: off screen, with
    /// nothing left to report.
    /// `far` is its dashboard when that isn't the one on screen.
    func drop(id: String, profile: String, far: UUID?) {
        let key = PresentedConfirm.panelKey(id: id, profile: profile, far: far)
        dropped.insert(key)
        userTurnWhenShown[key] = nil
        if let index = prompts.firstIndex(where: { $0.panelKey == key }) { prompts.remove(at: index) }
    }

    /// Puts the confirmation whose notification was tapped on screen, ahead
    /// of others that wait: now, or once an exchange lists it.
    func show(id: String, profile: String, far: UUID?) {
        wanted = PresentedConfirm.panelKey(id: id, profile: profile, far: far)
        showWanted()
    }

    private func showWanted() {
        guard let wanted, let index = prompts.firstIndex(where: { $0.panelKey == wanted }) else { return }
        self.wanted = nil
        guard index > 0 else { return }
        let prompt = prompts[index]
        prompts = [prompt] + prompts.filter { $0.panelKey != prompt.panelKey }
    }

    /// Takes confirmations whose time ran out off screen (the host counts
    /// them as expired, never a yes).
    func dropExpired(at now: Date = Date()) {
        guard prompts.contains(where: { $0.isExpired(at: now) }) else { return }
        prompts.removeAll { $0.isExpired(at: now) }
        let listed = Set(prompts.map(\.panelKey))
        userTurnWhenShown = userTurnWhenShown.filter { listed.contains($0.key) }
    }

    /// A profile the dashboard (`far`: another combined one's) no longer
    /// lists: its confirmations go.
    func forget(profilesOtherThan listed: [String], far: UUID? = nil) {
        prompts.removeAll { prompt in prompt.farDashboard == far && !listed.contains { Self.sameProfile($0, prompt.profile) } }
    }

    /// Another combined dashboard no longer kept connected (or no longer
    /// combined, or now on screen): its confirmations go, as it's asked
    /// again once it's kept or on screen.
    func forget(farDashboardsOtherThan kept: Set<UUID>) {
        prompts.removeAll { prompt in prompt.farDashboard.map { !kept.contains($0) } ?? false }
    }

    /// A profile switch: the confirmations stay while the dashboard is the
    /// one they came from.
    func leave(unlessFrom dashboard: String?) {
        guard dashboard == nil || dashboard != self.dashboard else { return }
        leave()
    }

    /// Leaving a host: nothing of its stays on screen.
    func leave() {
        dashboard = nil
        latest = [:]
        prompts = []
        userTurnWhenShown = [:]
        cardsProfile = nil
        seenCardIDs = nil
    }

    /// Answers still waiting to reach a dashboard's host, a Say instead's
    /// words included, go with its saved chats when it's signed out of or
    /// removed (issue 2041): the next sign-in may be another account. Nil
    /// forgets every dashboard's.
    func forgetAnswers(dashboardID: UUID?) {
        guard let dashboardID else {
            defaults.removeObject(forKey: Self.resultsKey)
            return
        }
        guard var all = defaults.dictionary(forKey: Self.resultsKey) as? [String: [[String: Any]]] else { return }
        let prefix = "\(dashboardID.uuidString)|"
        all = all.filter { !$0.key.hasPrefix(prefix) }
        if all.isEmpty {
            defaults.removeObject(forKey: Self.resultsKey)
        } else {
            defaults.set(all, forKey: Self.resultsKey)
        }
    }

    private func results(for scope: String) -> [[String: Any]] {
        let all = defaults.dictionary(forKey: Self.resultsKey) as? [String: [[String: Any]]] ?? [:]
        return all[scope] ?? []
    }

    private func setResults(_ list: [[String: Any]], for scope: String) {
        var all = defaults.dictionary(forKey: Self.resultsKey) as? [String: [[String: Any]]] ?? [:]
        all[scope] = list.isEmpty ? nil : list
        defaults.set(all, forKey: Self.resultsKey)
    }
}

/// The live call's tool for confirmations: the model reads what waits and
/// answers it, but a confirm only goes through on the user's own words.
/// Descriptions and answers are for the model, not UI copy.
@MainActor
enum PresentVoiceTool {
    static let name = "present_confirm"
    nonisolated static let key = "present"
    /// What the call's model hears for an id no confirmation of its own has.
    nonisolated static let noSuchConfirmation = "No confirmation with that id is waiting. List them again."

    static let tool = VoiceHostTool(
        name: name,
        description: "Confirmations Hermes is waiting on, shown on the user's screen as a panel. list: what's waiting. "
            + "confirm: only right after the user said yes or the confirming phrase out loud in this call; Conduit "
            + "checks their words and refuses otherwise. decline: only right after the user said no or not now out "
            + "loud in this call; Conduit checks their words too and refuses otherwise. Before asking, "
            + "tell the user in a sentence what it will do (from its title and preview). List once early in the call: "
            + "some may be waiting from before it.",
        parameters: [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["list", "confirm", "decline"]],
                "id": ["type": "string", "description": "confirm, decline: the confirmation's id from list."],
            ],
            "required": ["action"],
        ],
        key: key
    )

    private static let alreadyAnswered = ["error": "Already answered on the screen; nothing to do."]

    static func describe(_ prompt: PresentedConfirm) -> [String: Any] {
        var entry: [String: Any] = ["id": prompt.id, "title": prompt.title, "preview": String(prompt.preview.prefix(600)),
                                    "action": prompt.actionLabel]
        if !prompt.spokenYes.isEmpty { entry["confirming_phrases"] = prompt.spokenYes }
        // A yes on the call allows only this one action on the computer, not the chat.
        if prompt.computer?.run == true { entry["action"] = "Allow Once" }
        // Your agent asks before it shares this in a room with other people's agents.
        if let room = prompt.room {
            // Run work: it asks before it starts work for that room, or sends its
            // running work more (confirm does it).
            let key = !room.work ? "room" : prompt.actionLabel == "Send" ? "sends_to_work_for_room" : "starts_work_for_room"
            entry[key] = room.name.isEmpty ? "a room" : room.name
            // Work never starts on a plain yes, which may have answered something else.
            if room.work { entry["plain_yes_counts"] = false }
        }
        // A linked person's Hermes asks; a question has nothing to confirm.
        if let link = prompt.link {
            entry["asked_by"] = link.name.isEmpty ? "a linked person's Hermes" : "\(link.name)'s Hermes"
            if !link.share { entry["can_confirm"] = false }
        }
        return entry
    }

    /// The quiet note a live model gets when one arrives mid-call. GPT-Live
    /// may have no tool to answer with (Codex's GA endpoint takes no
    /// markers), so Conduit answers from the user's own words there, and
    /// its model is told to wait for that (issue 4605).
    static func note(for prompt: PresentedConfirm, mode: LiveVoiceModeName? = nil) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: describe(prompt), options: [.sortedKeys])) ?? Data()
        let details = String(data: data, encoding: .utf8) ?? ""
        let gptLive = mode == .gptLive
        if !prompt.canConfirm {
            let no = gptLive ? "Conduit hears it if they say no, they won't answer" : "call \(name) with decline and its id if they say no, they won't answer"
            return "[A linked person's Hermes asked the user something on their screen: \(details). At the next natural pause, tell the user in a sentence; they type their answer on the panel, or \(no). Don't interrupt the user for it.]"
        }
        if gptLive {
            return "[Hermes put a confirmation on the user's screen: \(details). At the next natural pause, tell the user in a sentence what it will do and ask whether to go ahead. Conduit hears their answer and answers the panel itself, then tells you how it went: don't delegate their yes or no to Hermes, and never say it's sent or done before Conduit says it was confirmed. If Conduit says nothing about it, their words weren't a clear yes or no: ask them to say yes or no, or tap the panel. Don't interrupt the user for it.]"
        }
        return "[Hermes put a confirmation on the user's screen: \(details). At the next natural pause, tell the user in a sentence what it will do and ask whether to go ahead; then call \(name) with confirm or decline and its id. Don't interrupt the user for it.]"
    }

    /// What GPT-Live hears once Conduit answered a confirmation from the
    /// user's words; nil when it was answered on the screen meanwhile.
    static func spokenAnswerNote(_ prompt: PresentedConfirm, outcome: PresentedConfirmOutcome, answered: Bool) -> String {
        guard answered else {
            return "[The confirmation \"\(prompt.title)\" was already answered on the screen or is no longer waiting; nothing was changed by voice. Don't say it was sent or done unless Hermes reports it.]"
        }
        if outcome == .confirmed {
            return "[The user said yes out loud, so Conduit confirmed \"\(prompt.title)\" on their screen and Hermes goes ahead with it now. Tell them in a few words that it's going ahead. Don't delegate it again, and don't say it's sent or done: Hermes reports when it is.]"
        }
        return "[The user said no out loud, so Conduit declined \"\(prompt.title)\" on their screen; Hermes won't do it. Acknowledge it in a few words, and don't delegate it.]"
    }

    /// One call. `lastUserTurn` is the user's most recent turn in the call,
    /// which a confirm needs to be a yes said after the confirmation appeared.
    /// `profile` is the call's: only its own confirmations are listed and
    /// answered (another bot's waits on its panel, for a tap).
    static func run(
        _ arguments: [String: Any], sync: PresentedScreensSync, profile: String? = nil,
        lastUserTurn: @escaping @MainActor () -> (id: UUID?, text: String),
        answer: @MainActor (PresentedConfirm, PresentedConfirmOutcome) async -> Void
    ) async -> [String: String] {
        let action = arguments["action"] as? String ?? "list"
        let own = profile.map { sync.prompts(from: $0) } ?? sync.prompts.filter { !$0.isExpired() }
        if action == "list" {
            let waiting = own.map(describe)
            let data = (try? JSONSerialization.data(withJSONObject: waiting, options: [.sortedKeys])) ?? Data()
            return ["confirmations": String(data: data, encoding: .utf8) ?? "[]"]
        }
        guard let id = arguments["id"] as? String,
              let prompt = own.first(where: { $0.id == id }) else {
            return ["error": Self.noSuchConfirmation]
        }
        switch action {
        case "confirm":
            guard prompt.canConfirm else {
                return ["error": "Nothing to confirm: it's their question. The user answers it on the panel with Say instead, or decline it if they don't want to."]
            }
            // Room work takes only its phrase ("start it"), never a bare yes.
            let bareYes = prompt.room?.work != true
            guard await userSaid({ prompt.isConfirmed(by: $0, bareYes: bareYes) }, to: prompt, sync: sync,
                                 lastUserTurn: lastUserTurn) else {
                guard stillWaiting(prompt, sync: sync) else { return alreadyAnswered }
                // Room work takes only its phrase, so asking for a yes wouldn't do.
                if prompt.room?.work == true {
                    guard let phrase = prompt.spokenYes.first else {
                        return ["error": "Not confirmed. Ask the user to answer it on the screen."]
                    }
                    let what = prompt.actionLabel == "Send" ? "send to work" : "start work"
                    return ["error": "Not confirmed: a plain yes doesn't \(what). Ask the user to say \"\(phrase)\", and confirm only after they do."]
                }
                return ["error": "Not confirmed: the user's own words weren't a yes. Ask them, and confirm only after they say yes."]
            }
            // Tapped while their words arrived: the tap stands.
            guard stillWaiting(prompt, sync: sync) else { return alreadyAnswered }
            await answer(prompt, .confirmed)
            return ["result": "Confirmed. Hermes goes ahead."]
        case "decline":
            // Like a confirm, a decline is the user's: their own no, said
            // after it appeared. Else the panel stays for their tap.
            guard await userSaid({ prompt.isDeclined(by: $0) }, to: prompt, sync: sync, lastUserTurn: lastUserTurn) else {
                guard stillWaiting(prompt, sync: sync) else { return alreadyAnswered }
                return ["error": "Not declined: the user's own words weren't a no. It stays on their screen for them to answer; ask them, and decline only after they say no."]
            }
            // Tapped while their words arrived: the tap stands.
            guard stillWaiting(prompt, sync: sync) else { return alreadyAnswered }
            await answer(prompt, .declined)
            return ["result": "Declined. Hermes won't do it."]
        default:
            return ["error": "Unknown action."]
        }
    }

    private static func stillWaiting(_ prompt: PresentedConfirm, sync: PresentedScreensSync) -> Bool {
        sync.prompts.contains { $0.isSame(as: prompt) && !$0.isExpired() }
    }

    /// Whether the user's last turn, said after `prompt` appeared, answers
    /// it as `answers` reads it. Their words reach Conduit a moment after
    /// the model heard them, so they're waited for, up to 2 seconds, while
    /// it still waits.
    private static func userSaid(
        _ answers: @escaping @MainActor (String) -> Bool, to prompt: PresentedConfirm, sync: PresentedScreensSync,
        lastUserTurn: @escaping @MainActor () -> (id: UUID?, text: String)
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        func said() -> Bool {
            let turn = lastUserTurn()
            // A turn from before the panel appeared answers something else.
            // Read each time: a turn folded while this waits moves it.
            if let shownAfter = sync.userTurnWhenShown[prompt.panelKey], turn.id == shownAfter { return false }
            return answers(turn.text)
        }
        while !said() {
            guard stillWaiting(prompt, sync: sync), ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        }
        return true
    }
}
