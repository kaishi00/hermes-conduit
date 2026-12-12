import Foundation

/// The words on a Conduit notification, in the App Language (#1144).
///
/// The phone writes the chrome and the host sends the content: the title
/// names what happened ("Approval needed"), from the event type or the
/// host's `title_label`, and the host's own body, chat title
/// (`session_title`) and call details fill in the rest. Compiled into the
/// app and the Notification Service Extension, each with its own
/// `AppLocalization` over the app's String Catalog.
enum NotificationCopy {
    /// The private fallback for a notification that shows no content: Show
    /// previews off, or a push Conduit can't verify. Kept message for
    /// message with the relay's generic copy (`genericCopy` in
    /// hermes-conduit-notifier's relay/src/server.mjs), in the App Language:
    /// a change there belongs here too. `name`: the bot the push is from
    /// (`botName`), so a call says "Cortana wants to talk" (issue 2540);
    /// Hermes for a push that doesn't say.
    static func generic(for type: String?, name: String = NotificationCopy.mainBotName) -> (title: String, body: String) {
        let named = name != mainBotName
        switch type {
        case "approval.needed":
            return (AppLocalization.string("Approval needed"),
                    named ? AppLocalization.string("\(name) is waiting for your approval.") : AppLocalization.string("Hermes is waiting for your approval."))
        case "input.needed":
            return (AppLocalization.string("Input needed"),
                    named ? AppLocalization.string("\(name) needs your response before it can continue.")
                        : AppLocalization.string("Hermes needs your response before it can continue."))
        case "turn.failed":
            return (AppLocalization.string("Turn failed"), AppLocalization.string("A Hermes turn could not be completed."))
        case "background_task.finished":
            return (AppLocalization.string("Background task finished"), AppLocalization.string("A delegated task has finished."))
        case "call.requested":
            return (callTitle(name: name),
                    named ? AppLocalization.string("Tap to talk to \(name).") : AppLocalization.string("Tap to talk to Hermes."))
        case "phone.changes":
            return (named ? AppLocalization.string("\(name) has a change for you") : AppLocalization.string("Hermes has a change for you"),
                    AppLocalization.string("Tap to review it in Conduit."))
        case "room.invite":
            return (AppLocalization.string("Room invite"), AppLocalization.string("Someone you've linked with invited you to a room."))
        case "feed.report":
            return (AppLocalization.string("New report"), AppLocalization.string("One of your Inbox feeds has a new report."))
        default:
            return (AppLocalization.string("Response ready"),
                    named ? AppLocalization.string("\(name) has finished responding.") : AppLocalization.string("Hermes has finished responding."))
        }
    }

    /// A call's title, from the bot that calls (issue 2540): "Cortana wants
    /// to talk", "Hermes wants to talk" for a main bot nobody named.
    static func callTitle(name: String) -> String {
        name == mainBotName ? AppLocalization.string("Hermes wants to talk") : AppLocalization.string("\(name) wants to talk")
    }

    /// The bot a push is from, as its call rings it (HermesCallerName.name,
    /// which the extension doesn't build: keep the two in step), run on the
    /// content `named` gave, which holds the main bot's Conduit name: its
    /// name, else its profile id capitalized, and Hermes for an unnamed main
    /// bot or a push that names no profile.
    static func botName(_ content: [String: Any]) -> String {
        let id = oneLine(content["profile"])
        guard !id.isEmpty else { return mainBotName }
        // A name that is only the profile id says nothing more than the id.
        let given = oneLine(content["profile_name"])
        let name = given.lowercased() == id.lowercased() ? "" : given
        if !name.isEmpty { return name }
        return id.lowercased() == "default" ? mainBotName : String(id.prefix(1)).uppercased() + String(id.dropFirst())
    }

    /// What a verified push shows with Show in notifications on Full
    /// previews: nil for a part the generic copy keeps.
    ///
    /// A push whose decrypted content names a `title_label` gets that
    /// label's title, joined with the chat's title when the host sent one;
    /// a call composes its line from the call's outcome, and a room invite
    /// says who invited you to which room. Any other title or body is the
    /// host's own text (an older plugin, a tool's prompt title).
    /// The subtitle names the profile (`profileLine`), unless the title
    /// already does: a reply outside a named chat is titled by its bot. A reply whose
    /// notification Hermes wrote shows its `headline` as the title. A
    /// private Pulse push (`private`) answers with a generic line, not the
    /// host's own words.
    static func preview(_ content: [String: Any]) -> (title: String?, subtitle: String?, body: String?) {
        let hostTitle = nonEmpty(content["title"])
        let hostBody = nonEmpty(content["body"])
        guard let label = nonEmpty(content["title_label"]) else {
            return (hostTitle, profileLine(content, title: hostTitle), hostBody)
        }
        if label == "room.invite" {
            let title = roomInviteTitle(content["room"]) ?? hostTitle
            return (title, profileLine(content, title: title),
                    AppLocalization.string("Choose which of your agents join, or decline."))
        }
        // A reply whose notification Hermes wrote (conduit_notify, #1415):
        // its heading is the title, and the subtitle says which chat.
        if label == "response.ready", let headline = nonEmpty(content["headline"]) {
            let chat = chatTitle(content)
            let subtitle = [chat, profileLine(content, title: chat)].compactMap { $0 }.joined(separator: " · ")
            return (headline, subtitle.isEmpty ? nil : subtitle, hostBody)
        }
        var title = labelTitle(label, content: content)
        if title == nil, label.hasPrefix("pulse.") {
            // Main's label list doesn't know pulse labels; pulse's table
            // does (the brief's count and friends).
            title = pulseTitle(for: label, count: content["count"] as? Int)
        }
        let finalTitle = title ?? hostTitle
        // A call's title names its bot already.
        let subtitle = label == "call.requested" && title != nil ? nil : profileLine(content, title: finalTitle)
        if label == "call.requested", let call = content["call"] as? [String: Any], let line = callLine(call, name: botName(content)) {
            return (finalTitle, subtitle, line)
        }
        if label.hasPrefix("pulse."), content["private"] as? Bool == true {
            // A private Pulse push (a birthday, a gift, health or money;
            // notifier 0.104.0): the host sent only this line, in English.
            return (finalTitle, subtitle, AppLocalization.string("Pulse has something for you."))
        }
        if label == "approval.needed", let hostBody {
            // Hermes' explanation, which the plugin sends as written, in
            // the App Language when Hermes wrote it (#1589).
            return (finalTitle, subtitle, HermesApprovalText.description(hostBody))
        }
        return (finalTitle, subtitle, hostBody)
    }

    /// What a verified push shows with Chat names (#1415): the chat's title
    /// (a reply outside a named chat takes its bot's name instead) and the
    /// profile when the title doesn't already say it, and none of Hermes'
    /// words, so the body stays the
    /// generic one. Only a title Conduit writes from the `title_label`
    /// counts, never the host's own title, which may quote a tool's prompt.
    static func chatNames(_ content: [String: Any]) -> (title: String?, subtitle: String?) {
        let label = nonEmpty(content["title_label"])
        let title = label.flatMap { labelTitle($0, content: content) }
        // A call's title names its bot already.
        return (title, label == "call.requested" && title != nil ? nil : profileLine(content, title: title))
    }

    /// The title a `title_label` gives, with the chat's title when the host
    /// sent one: nil for a label Conduit doesn't know.
    private static func labelTitle(_ label: String, content: [String: Any]) -> String? {
        let sessionTitle = chatTitle(content)
        if label == "feed.report" {
            // The feed's name, which the user gave it, as a chat's title.
            return nonEmpty(oneLine((content["feed"] as? [String: Any])?["name"])) ?? AppLocalization.string("New report")
        }
        if label == "response.ready" {
            // The most common push: a reply outside a named chat is titled by
            // the bot that wrote it, not "Response ready" over its name, which
            // spent a line of the preview saying what every reply says.
            return sessionTitle ?? replyBotName(content) ?? AppLocalization.string("Response ready")
        } else if let heading = label == "call.requested" ? callTitle(name: botName(content)) : heading(for: label) {
            return sessionTitle.map { "\(heading) · \($0)" } ?? heading
        }
        return phoneTitle(for: label)
    }

    /// The chat's title with where the chat lives (`place`: its scheduled
    /// job, the work a Bot Chat's answer is about, its project; the plugin's
    /// push_place), so a push says at a glance where it came from (Fabrice,
    /// 2026-11-29): "Conduit · Fix the login bug". The place alone for a
    /// chat with no title yet (a scheduled job's run, titled once it ends)
    /// or one titled only by its bot (a Bot Chat: "W3 · Fix the export",
    /// with the bot named under it), and the chat's title alone when it
    /// already starts with the place ("Daily digest · Nov 29 08:00"). In the
    /// title, not the subtitle: a push with the bot's face is a message
    /// from the bot, whose name takes the subtitle's line.
    static func chatTitle(_ content: [String: Any]) -> String? {
        let chat = nonEmpty(oneLine(content["session_title"]))
        guard let place = nonEmpty(oneLine(content["place"])) else { return chat }
        guard let chat, chat.lowercased() != botName(content).lowercased() else { return place }
        return chat.lowercased().hasPrefix(place.lowercased()) ? chat : "\(place) · \(chat)"
    }

    /// The push's content with the main bot named as Conduit names it
    /// (AppState.profileDisplayName, Eric 2026-10-28): the name given it in
    /// Conduit, `mainName`, wins over its bot's name, and an unnamed one is
    /// "Hermes", not "Default". The host titles a Bot Chat with the bot's
    /// name, so a chat title that is only that name is renamed with it.
    static let mainBotName = "Hermes"

    /// The name given the main profile on a push's dashboard: the one its
    /// key was made for, else the dashboard open in the app.
    static func mainName(dashboardID: String?, activeDashboardID: String?, names: [String: String]) -> String? {
        (dashboardID ?? activeDashboardID).flatMap(UUID.init(uuidString:)).flatMap { names[$0.uuidString] }
    }

    static func named(_ content: [String: Any], mainName: String?) -> [String: Any] {
        let profile = nonEmpty(content["profile"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard profile == "default" else { return content }
        // "Default" or "Hermes" names it no more than an unnamed main bot.
        let given = (nonEmpty(content["profile_name"])?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { ["default", mainBotName.lowercased()].contains($0.lowercased()) ? nil : $0 }
        let renamed = (mainName?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty || $0 == mainBotName ? nil : $0 }
        let name = renamed ?? given ?? mainBotName
        // An older plugin titles an unnamed main bot's chat "Default".
        let hostNames = given.map { [$0] } ?? ["Default", mainBotName]
        var content = content
        if renamed != nil || given != nil { content["profile_name"] = name } else { content.removeValue(forKey: "profile_name") }
        if let chat = nonEmpty(content["session_title"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           hostNames.contains(where: { $0.caseInsensitiveCompare(chat) == .orderedSame }) {
            content["session_title"] = name
        }
        return content
    }

    /// Which profile the push came from (#1415): its bot's name
    /// (`profile_name`, unless it is only the id), else its id capitalized, left out for an unnamed default
    /// profile and when the title already ends with it (a Bot Chat's).
    static func profileLine(_ content: [String: Any], title: String?) -> String? {
        // Routing reads a profile id trimmed and lowercased, so "Default" is the default too.
        // Spelled on one line as `botName` spells it, so a reply titled by its
        // bot, a Bot Chat titled by its name and the bot's picture name it once.
        let profile = nonEmpty(oneLine(content["profile"]))
        // A name that is only the id names it no more than the id (BotProfile.displayLabel).
        let given = nonEmpty(oneLine(content["profile_name"]))
        guard let name = given.flatMap({ $0.lowercased() == profile?.lowercased() ? nil : $0 })
            ?? profile.flatMap({ $0.lowercased() == "default" ? nil : String($0.prefix(1)).uppercased() + String($0.dropFirst()) })
        else { return nil }
        if let title = title.map({ oneLine($0).lowercased() }),
           title == name.lowercased() || title.hasSuffix(" · \(name.lowercased())") { return nil }
        return name
    }

    /// The bot a push came from, as `profileLine` names it, and "Hermes"
    /// for an unnamed main bot: nil only for a push that names no profile.
    private static func replyBotName(_ content: [String: Any]) -> String? {
        if let name = profileLine(content, title: nil) { return name }
        return nonEmpty(content["profile"]) == nil ? nil : mainBotName
    }

    private static func heading(for label: String) -> String? {
        switch label {
        case "approval.needed": return AppLocalization.string("Approval needed")
        case "input.needed": return AppLocalization.string("Input needed")
        case "turn.failed": return AppLocalization.string("Turn failed")
        case "background_task.finished": return AppLocalization.string("Task finished")
        default: return nil
        }
    }

    /// What Pulse brings (`pulse.<kind>`), titled by itself: its chat is
    /// hidden. A report says how many things it noticed (`count`).
    private static func pulseTitle(for label: String, count: Int?) -> String? {
        switch label {
        case "pulse.noticed":
            guard let count, count > 1 else { return AppLocalization.string("Pulse noticed something") }
            return AppLocalization.string("Pulse noticed \(count) things")
        case "pulse.brief": return AppLocalization.string("Your morning brief")
        case "pulse.followup": return AppLocalization.string("Pulse · Follow-up")
        default: return nil
        }
    }

    /// A calendar, reminder or alarm change, or a shortcut run, Hermes asks for
    /// (`phone.<kind>`) or makes on its own (`phone.auto.<kind>`).
    private static func phoneTitle(for label: String) -> String? {
        switch label {
        case "phone.add_event": return AppLocalization.string("Hermes wants to add an event")
        case "phone.update_event": return AppLocalization.string("Hermes has a calendar change")
        case "phone.delete_event": return AppLocalization.string("Hermes wants to remove an event")
        case "phone.add_reminder": return AppLocalization.string("Hermes wants to add a reminder")
        case "phone.update_reminder": return AppLocalization.string("Hermes wants to change a reminder")
        case "phone.complete_reminder": return AppLocalization.string("Hermes wants to complete a reminder")
        case "phone.delete_reminder": return AppLocalization.string("Hermes wants to remove a reminder")
        case "phone.set_alarm": return AppLocalization.string("Hermes wants to set an alarm")
        case "phone.set_timer": return AppLocalization.string("Hermes wants to start a timer")
        case "phone.cancel_alarm": return AppLocalization.string("Hermes wants to cancel an alarm")
        case "phone.run_shortcut": return AppLocalization.string("Hermes wants to run a shortcut")
        case "phone.add_contact": return AppLocalization.string("Hermes wants to add a contact")
        case "phone.update_contact": return AppLocalization.string("Hermes wants to change a contact")
        case "phone.delete_contact": return AppLocalization.string("Hermes wants to delete a contact")
        case "phone.send_photo": return AppLocalization.string("Hermes wants to see a photo")
        case "phone.auto.add_event": return AppLocalization.string("Hermes is adding an event")
        case "phone.auto.add_reminder": return AppLocalization.string("Hermes is adding a reminder")
        case "phone.auto.set_alarm": return AppLocalization.string("Hermes is setting an alarm")
        case "phone.auto.set_timer": return AppLocalization.string("Hermes is starting a timer")
        case "phone.auto.run_shortcut": return AppLocalization.string("Hermes is running a shortcut")
        case "phone.change": return AppLocalization.string("Hermes has a change for you")
        default: return nil
        }
    }

    /// Who invited you to which room (Linked Rooms), from the room the host
    /// sent: its name, and the name its Link shows for the person, which a
    /// Link without one leaves out. Nil without the room's name.
    private static func roomInviteTitle(_ room: Any?) -> String? {
        guard let room = room as? [String: Any], let name = nonEmpty(room["name"]) else { return nil }
        guard let sender = nonEmpty(room["from"]) else { return AppLocalization.string("Someone invited you to \(name)") }
        return AppLocalization.string("\(sender) invited you to \(name)")
    }

    /// A call request's line, as the app's own call notification says it
    /// (HermesCallCopy.summary, which the extension can't link): what Hermes
    /// waits on, its reason, else how the job ended. Keep the two in step.
    /// `name`: the bot that calls (`botName`).
    static func callLine(_ call: [String: Any], name: String = NotificationCopy.mainBotName) -> String? {
        let reason = nonEmpty(call["reason"])
        let job = nonEmpty(call["title"])
        let outcome: String
        switch call["kind"] as? String {
        case "approval": outcome = callOutcome(.approval, name: name)
        case "question": outcome = callOutcome(.question, name: name)
        case let kind?:
            if call["origin"] as? String == "alert" {
                return callOutcome(.problem, name: name)
            }
            if let reason { return reason }
            switch (kind, job) {
            case ("done", let job?): return AppLocalization.string("“\(job)” finished.")
            case ("done", nil): return AppLocalization.string("Your job finished.")
            case ("failed", let job?): return AppLocalization.string("“\(job)” failed.")
            case ("failed", nil): return AppLocalization.string("Your job failed.")
            case ("stopped", let job?): return AppLocalization.string("“\(job)” stopped before finishing.")
            case ("stopped", nil): return AppLocalization.string("Your job stopped before finishing.")
            case (_, let job?): return AppLocalization.string("“\(job)” ended.")
            case (_, nil): return AppLocalization.string("Your job ended.")
            }
        case nil:
            return nil
        }
        // An approval call's reason is the approval's description: Hermes'
        // own texts in the App Language (#1589), as HermesCallCopy.summary.
        let said = call["kind"] as? String == "approval" ? reason.map(HermesApprovalText.description) : reason
        return said.map { outcome + " " + $0 } ?? outcome
    }

    /// What a call waits on, said of the bot that calls (issue 2540):
    /// "Cortana needs your OK.", with Hermes' own lines for a main bot
    /// nobody named. HermesCallCopy.outcome says the same.
    enum CallWait { case approval, question, problem }

    static func callOutcome(_ wait: CallWait, name: String) -> String {
        let named = name != mainBotName
        switch wait {
        case .approval:
            return named ? AppLocalization.string("\(name) needs your OK.") : AppLocalization.string("Hermes needs your OK.")
        case .question:
            return named ? AppLocalization.string("\(name) has a question for you.") : AppLocalization.string("Hermes has a question for you.")
        case .problem:
            return named ? AppLocalization.string("\(name) ran into a problem with your request.")
                : AppLocalization.string("Hermes ran into a problem with your request.")
        }
    }

    /// A name or title on one line: whitespace runs collapsed to one space
    /// and the ends trimmed. Every spelling of a bot's name goes through it
    /// (`botName`, `profileLine` and the bot's picture), so they agree and a
    /// name is never shown twice in two spellings.
    static func oneLine(_ value: Any?) -> String {
        ((value as? String) ?? "").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
