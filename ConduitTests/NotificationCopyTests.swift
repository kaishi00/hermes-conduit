//
//  NotificationCopyTests.swift
//
//  Notifications in the App Language (#1144): the phone writes a
//  notification's chrome from the event type or the host's `title_label`,
//  and keeps the host's content (body, chat title, call details).
//

import UserNotifications
import XCTest
@testable import Conduit

final class NotificationCopyTests: XCTestCase {
    private let standardDefaults = UserDefaults.standard

    override func setUp() {
        super.setUp()
        standardDefaults.set("en", forKey: AppLanguageStore.defaultsKey)
    }

    override func tearDown() {
        standardDefaults.removeObject(forKey: AppLanguageStore.defaultsKey)
        super.tearDown()
    }

    func testGenericCopyFollowsTheAppLanguage() {
        XCTAssertEqual(NotificationCopy.generic(for: "approval.needed").title, "Approval needed")
        standardDefaults.set("zh-Hans", forKey: AppLanguageStore.defaultsKey)
        let copy = NotificationCopy.generic(for: "approval.needed")
        XCTAssertEqual(copy.title, "需要批准")
        XCTAssertEqual(copy.body, "Hermes 正在等待你的批准。")
    }

    func testGenericCopyCoversEveryAlertType() {
        XCTAssertEqual(NotificationCopy.generic(for: "phone.changes").title, "Hermes has a change for you")
        XCTAssertEqual(NotificationCopy.generic(for: "call.requested").body, "Tap to talk to Hermes.")
        XCTAssertEqual(NotificationCopy.generic(for: nil).title, "Response ready")
    }

    func testLabelledTitleJoinsTheChatTitle() {
        let preview = NotificationCopy.preview([
            "title": "Approval needed · Deploy", "title_label": "approval.needed",
            "session_title": "Deploy", "body": "rm -rf build",
        ])
        XCTAssertEqual(preview.title, "Approval needed · Deploy")
        XCTAssertEqual(preview.body, "rm -rf build")

        standardDefaults.set("zh-Hans", forKey: AppLanguageStore.defaultsKey)
        let chinese = NotificationCopy.preview([
            "title": "Approval needed · Deploy", "title_label": "approval.needed", "session_title": "Deploy",
        ])
        XCTAssertEqual(chinese.title, "需要批准 · Deploy")
        XCTAssertNil(chinese.body, "no host body: the generic body stays")
    }

    func testReplyTitleIsTheChatTitleElseResponseReady() {
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Trip plan", "body": "Done.",
        ]).title, "Trip plan")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "body": "Done.",
        ]).title, "Response ready", "a push that names no profile")
    }

    func testReplyOutsideANamedChatIsTitledByItsBot() {
        let preview = NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "profile_name": "Kaleb", "body": "Done.",
        ])
        XCTAssertEqual(preview.title, "Kaleb")
        XCTAssertNil(preview.subtitle, "the title already names the bot")
        XCTAssertEqual(preview.body, "Done.")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "response.ready", "profile": "angelos"]).title, "Angelos")
        XCTAssertEqual(NotificationCopy.chatNames(["title_label": "response.ready", "profile": "kaleb", "profile_name": "Kaleb"]).title,
                       "Kaleb")
        let main = NotificationCopy.named(["title_label": "response.ready", "profile": "default"], mainName: nil)
        XCTAssertEqual(NotificationCopy.preview(main).title, "Hermes")
        // A chat's title still wins, with the bot under it; other kinds keep their label.
        let chat = NotificationCopy.preview(["title_label": "response.ready", "profile": "kaleb", "session_title": "Trip plan"])
        XCTAssertEqual(chat.title, "Trip plan")
        XCTAssertEqual(chat.subtitle, "Kaleb")
        // Spelled as the bot's picture spells its sender, so it's named once.
        let spaced: [String: Any] = ["title_label": "response.ready", "profile": "cerebro", "profile_name": " Segundo  Cérebro "]
        XCTAssertEqual(NotificationCopy.preview(spaced).title, NotificationCopy.botName(spaced))
        XCTAssertEqual(NotificationCopy.preview(spaced).title, "Segundo Cérebro")
        XCTAssertEqual(NotificationCopy.preview(spaced.merging(["session_title": "Trip"]) { $1 }).subtitle, "Segundo Cérebro")
        // A Bot Chat titled with the same doubled spelling names it once.
        let botChat = NotificationCopy.preview(spaced.merging(["session_title": "Segundo  Cérebro"]) { $1 })
        XCTAssertNil(botChat.subtitle)
        XCTAssertEqual(NotificationCopy.preview(["title_label": "response.ready", "profile": " second  brain "]).title, "Second brain")
        let approval = NotificationCopy.preview(["title_label": "approval.needed", "profile": "kaleb"])
        XCTAssertEqual(approval.title, "Approval needed")
        XCTAssertEqual(approval.subtitle, "Kaleb")
    }

    func testAPushSaysWhereItsChatLives() {
        // A project's chat: the project leads the chat's title.
        let project = NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "profile_name": "Kaleb",
            "session_title": "Fix the login bug", "place": "Conduit", "body": "Done.",
        ])
        XCTAssertEqual(project.title, "Conduit · Fix the login bug")
        XCTAssertEqual(project.subtitle, "Kaleb")
        XCTAssertEqual(NotificationCopy.chatNames([
            "title_label": "response.ready", "profile": "kaleb", "session_title": "Fix the login bug", "place": "Conduit",
        ]).title, "Conduit · Fix the login bug", "Chat names says it too")
        // A scheduled job's run, untitled until it ends, is its job.
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "place": "Daily digest",
        ]).title, "Daily digest")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "place": "Daily digest",
            "session_title": "Daily digest · Nov 29 08:00",
        ]).title, "Daily digest · Nov 29 08:00", "a title that says it already")
        // A Bot Chat's answer about a workstream: the work, with the bot under it.
        let work = NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "profile_name": "Kaleb",
            "session_title": "Kaleb", "place": "W3 · Fix the export",
        ])
        XCTAssertEqual(work.title, "W3 · Fix the export")
        XCTAssertEqual(work.subtitle, "Kaleb")
        // Other kinds join it after their heading; a headline keeps it in the subtitle.
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "approval.needed", "profile": "kaleb", "session_title": "Deploy", "place": "Conduit",
        ]).title, "Approval needed · Conduit · Deploy")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "profile": "kaleb", "profile_name": "Kaleb", "headline": "Report ready",
            "session_title": "Deploy", "place": "Conduit",
        ]).subtitle, "Conduit · Deploy · Kaleb")
        // No place: as before.
        XCTAssertEqual(NotificationCopy.preview(["title_label": "response.ready", "profile": "kaleb", "session_title": "Trip"]).title, "Trip")
    }

    func testPulsePushesAreTitledByWhatTheyBring() {
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "pulse.noticed", "count": 3, "title": "Pulse noticed 3 things", "body": "A · B · C",
        ]).title, "Pulse noticed 3 things")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "pulse.noticed", "count": 1]).title,
                       "Pulse noticed something")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "pulse.brief", "body": "Two things waited."]).title,
                       "Your morning brief")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "pulse.followup"]).title, "Pulse · Follow-up")
    }

    func testAPrivatePulsePushSaysOnlyThatPulseHasSomething() {
        let content: [String: Any] = [
            "title_label": "pulse.followup", "body": "Pulse has something for you.", "private": true,
        ]
        XCTAssertEqual(NotificationCopy.preview(content).title, "Pulse · Follow-up")
        XCTAssertEqual(NotificationCopy.preview(content).body, "Pulse has something for you.")
        standardDefaults.set("de", forKey: AppLanguageStore.defaultsKey)
        XCTAssertEqual(NotificationCopy.preview(content).body, "Pulse hat etwas für dich.")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "pulse.followup", "body": "Book it.", "private": "yes"]).body,
                       "Book it.", "only a private flag the plugin set")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "response.ready", "body": "Done.", "private": true]).body,
                       "Done.", "only on a Pulse push")
    }

    func testAChatsReplyPushOffersReplyOutsideRooms() {
        // Issue 3607: Reply on a finished reply, never on a room's or another kind's push.
        XCTAssertTrue(ChatReplyNotifications.offersReply(type: "response.ready", sessionID: "s1", roomID: nil))
        XCTAssertFalse(ChatReplyNotifications.offersReply(type: "response.ready", sessionID: "s1", roomID: "room-1"))
        XCTAssertFalse(ChatReplyNotifications.offersReply(type: "response.ready", sessionID: " ", roomID: nil))
        XCTAssertFalse(ChatReplyNotifications.offersReply(type: "turn.failed", sessionID: "s1", roomID: nil))
        XCTAssertFalse(ChatReplyNotifications.offersReply(type: "approval.needed", sessionID: "s1", roomID: nil))
        XCTAssertEqual(ChatReplyNotifications.replyText("  on my way \n"), "on my way")
        XCTAssertNil(ChatReplyNotifications.replyText("   "))
        XCTAssertNil(ChatReplyNotifications.replyText(nil))
    }

    func testPulsePushesOfferQuietForTodayWhereTheirPluginTakesIt() {
        let quiet: Set<String> = ["gw-home"]
        let offers = { (label: String?, gateway: String) in
            PulseNotifications.offersQuietToday(titleLabel: label, gatewayID: gateway, quietGateways: quiet)
        }
        XCTAssertTrue(offers("pulse.noticed", "gw-home"))
        XCTAssertTrue(offers("pulse.brief", " gw-home "))
        XCTAssertTrue(offers("pulse.followup", "gw-home"))
        XCTAssertFalse(offers("response.ready", "gw-home"))
        XCTAssertFalse(offers(nil, "gw-home"))
        XCTAssertFalse(offers("pulse.followup", "gw-other"))
        XCTAssertFalse(offers("pulse.followup", ""))

        // The button works without opening Conduit, in the App Language.
        let category = PulseNotifications.category()
        XCTAssertEqual(category.identifier, PulseNotifications.categoryIdentifier)
        XCTAssertEqual(category.actions.map(\.identifier), [PulseNotifications.quietTodayActionIdentifier])
        XCTAssertEqual(category.actions.first?.title, "Quiet for today")
        XCTAssertFalse(category.actions.first?.options.contains(.foreground) ?? true)
        // One that couldn't be done in the background keeps the push's dashboard and gateway to try again on.
        let target = PulseQuietTarget(dashboardID: UUID().uuidString, gatewayID: "gw-home")
        let retry = PulseNotifications.retryRequest(target: target)
        XCTAssertEqual(retry.identifier, PulseNotifications.retryIdentifier)
        XCTAssertNil(retry.trigger)
        XCTAssertEqual(retry.content.title, "Pulse isn't quiet yet")
        XCTAssertEqual(retry.content.body, "Tap to try again in Conduit.")
        XCTAssertEqual(PulseNotifications.retryTarget(retry.content.userInfo), target)
        let legacy = PulseQuietTarget(dashboardID: nil, gatewayID: "gw-home")
        XCTAssertEqual(PulseNotifications.retryTarget(PulseNotifications.retryRequest(target: legacy).content.userInfo), legacy)
        XCTAssertNil(PulseNotifications.retryTarget(PulseNotifications.retryRequest(target: nil).content.userInfo))
    }

    func testApprovalPushesOfferApproveOnlyForACommandTheyShow() {
        // Issue 3548 (Eric, 2026-11-30): never approve what wasn't shown.
        let command = "rm -rf build"
        let sha = ApprovalNotifications.commandSHA(command)
        // As the plugin names it (events.command_sha).
        XCTAssertEqual(sha, "17f69ae2697b61fda85f4efef12aad45a1bb7dda951b5dacf0132eb76e0807be")
        let sealed: [String: Any] = ["kind": "approval", "session_key": "sk-1", "description": "Clear the cache",
                                     "choices": ["once", "deny"], "push_answers": true,
                                     "command": command, "command_sha": sha]
        let category = { (decision: [String: Any]?, verified: Bool, previews: Bool) in
            ApprovalNotifications.category(type: "approval.needed", decision: decision, verified: verified, showsPreviews: previews)
        }
        XCTAssertEqual(category(sealed, true, true), ApprovalNotifications.categoryIdentifier)
        // Below Full previews, or not sealed: the command isn't shown.
        XCTAssertEqual(category(sealed, true, false), ApprovalNotifications.rejectOnlyCategoryIdentifier)
        XCTAssertEqual(category(sealed, false, true), ApprovalNotifications.rejectOnlyCategoryIdentifier)
        // A command its sha doesn't name is no command.
        var forged = sealed
        forged["command"] = "rm -rf /"
        XCTAssertNil(ApprovalNotifications.shownCommand(forged))
        XCTAssertEqual(category(forged, true, true), ApprovalNotifications.rejectOnlyCategoryIdentifier)
        var bare = sealed
        bare.removeValue(forKey: "command")
        XCTAssertEqual(category(bare, true, true), ApprovalNotifications.rejectOnlyCategoryIdentifier)
        // A plugin that takes no answer, or another push: no buttons.
        var older = sealed
        older.removeValue(forKey: "push_answers")
        XCTAssertNil(category(older, true, true))
        XCTAssertNil(ApprovalNotifications.category(type: "input.needed", decision: sealed, verified: true, showsPreviews: true))
        XCTAssertNil(category(nil, true, true))
        XCTAssertEqual(ApprovalNotifications.body(description: "Clear the cache", command: command), "Clear the cache\n\nrm -rf build")

        // Approve asks for the phone to be unlocked and runs in the background; Review opens Conduit.
        let shown = ApprovalNotifications.category(showingCommand: true)
        XCTAssertEqual(shown.identifier, ApprovalNotifications.categoryIdentifier)
        XCTAssertEqual(shown.actions.map(\.identifier), [ApprovalNotifications.approveActionIdentifier,
                                                         ApprovalNotifications.rejectActionIdentifier,
                                                         ApprovalNotifications.reviewActionIdentifier])
        XCTAssertEqual(shown.actions.map(\.title), ["Approve", "Reject", "Review"])
        XCTAssertTrue(shown.actions[0].options.contains(.authenticationRequired))
        XCTAssertFalse(shown.actions[0].options.contains(.foreground))
        XCTAssertTrue(shown.actions[1].options.contains(.destructive))
        XCTAssertTrue(shown.actions[2].options.contains(.foreground))
        XCTAssertEqual(ApprovalNotifications.category(showingCommand: false).actions.map(\.identifier),
                       [ApprovalNotifications.rejectActionIdentifier, ApprovalNotifications.reviewActionIdentifier])
    }

    func testAnApprovalAnswerThatDidNotGoSaysWhyAndOpensThePush() {
        let target = ApprovalAnswerTarget(dashboardID: nil, gatewayID: "gw", profile: "work", sessionID: "sk-1", commandSHA: "ab")
        XCTAssertEqual(target.body(approve: true) as NSDictionary, ["session_id": "sk-1", "choice": "once", "command_sha": "ab"])
        let reject = ApprovalAnswerTarget(dashboardID: nil, gatewayID: nil, profile: nil, sessionID: "sk-1", commandSHA: nil)
        XCTAssertEqual(reject.body(approve: false) as NSDictionary, ["session_id": "sk-1", "choice": "deny"])

        XCTAssertEqual(ApprovalAnswerOutcome.from(["ok": true, "status": "answered", "choice": "once"]), .answered)
        XCTAssertEqual(ApprovalAnswerOutcome.from(["status": "not_waiting"]), .notWaiting)
        XCTAssertEqual(ApprovalAnswerOutcome.from(["status": "too_late"]), .notWaiting)
        XCTAssertEqual(ApprovalAnswerOutcome.from(["status": "changed"]), .changed)
        XCTAssertEqual(ApprovalAnswerOutcome.from(["status": "refused"]), .failed)
        XCTAssertEqual(ApprovalAnswerOutcome.from(["status": "unconfirmed"]), .failed)
        XCTAssertEqual(ApprovalAnswerOutcome.from([:]), .failed)

        let push: [AnyHashable: Any] = ["aps": ["alert": "x"], "conduit": ["type": "approval.needed"]]
        XCTAssertNil(ApprovalNotifications.notSentRequest(.answered, approve: true, sessionID: "sk-1", push: push))
        let failed = ApprovalNotifications.notSentRequest(.failed, approve: true, sessionID: "sk-1", push: push)
        XCTAssertEqual(failed?.content.title, "Not approved")
        XCTAssertEqual(failed?.content.body, "Conduit couldn't reach Hermes in time. Tap to answer it in the chat.")
        XCTAssertNil(failed?.trigger)
        XCTAssertEqual((failed.flatMap { ApprovalNotifications.notSentPush($0.content.userInfo) }?["conduit"] as? [String: String])?["type"],
                       "approval.needed")
        let changed = ApprovalNotifications.notSentRequest(.changed, approve: false, sessionID: "sk-1", push: push)
        XCTAssertEqual(changed?.content.title, "Not rejected")
        XCTAssertEqual(changed?.content.body, "Hermes is waiting on another command now. Tap to review it.")
        // One per chat.
        XCTAssertEqual(changed?.identifier, failed?.identifier)
        XCTAssertNotEqual(ApprovalNotifications.notSentIdentifier(sessionID: "sk-2"), failed?.identifier)
        XCTAssertEqual(ApprovalNotifications.notSentRequest(.notWaiting, approve: true, sessionID: nil, push: push)?.content.body,
                       "Hermes wasn't waiting on it any more. Tap to open the chat.")
        // One that never left the phone doesn't blame the connection.
        XCTAssertEqual(ApprovalNotifications.notSentRequest(.unavailable, approve: true, sessionID: nil, push: push)?.content.body,
                       "Conduit couldn't answer it from the notification. Tap to answer it in the chat.")
    }

    func testAConfirmationOffersApproveOnlyWhenItsNotificationShowsAllOfIt() throws {
        // Issue 5409, by the same rule as an approval's command.
        func confirm(_ value: [String: Any], type: String = "phone.changes") -> ConfirmPush? {
            ApprovalNotifications.confirm(type: type, content: ["confirm": value])
        }
        let whole = try XCTUnwrap(confirm(["id": "p1", "title": "Allow github.merge?", "text": "Repo: conduit"]))
        XCTAssertEqual(whole.shown, ConfirmPush.Shown(title: "Allow github.merge?", text: "Repo: conduit"))
        XCTAssertEqual(ApprovalNotifications.category(confirm: whole, showsPreviews: true), ApprovalNotifications.categoryIdentifier)
        XCTAssertEqual(ApprovalNotifications.category(confirm: whole, showsPreviews: false),
                       ApprovalNotifications.rejectOnlyCategoryIdentifier)
        for partial in [["id": "p1"], ["id": "p1", "text": "Repo"], ["id": "p1", "title": "Allow?", "text": " "],
                        ["id": "p1", "title": "Allow?", "text": String(repeating: "x", count: 601)]] {
            let bare = try XCTUnwrap(confirm(partial))
            XCTAssertNil(bare.shown)
            XCTAssertEqual(ApprovalNotifications.category(confirm: bare, showsPreviews: true),
                           ApprovalNotifications.rejectOnlyCategoryIdentifier)
        }
        XCTAssertNil(confirm(["title": "Allow?", "text": "x"]))
        XCTAssertNil(confirm(["id": "p1", "title": "Allow?", "text": "x"], type: "response.ready"))

        let target = ApprovalAnswerTarget(dashboardID: nil, gatewayID: nil, profile: nil, sessionID: "p1", commandSHA: nil,
                                          confirmID: "p1")
        XCTAssertEqual(target.body(approve: true, installationID: "install-1") as NSDictionary,
                       ["installation_id": "install-1", "id": "p1", "outcome": "confirmed"])
        XCTAssertEqual(target.body(approve: false, installationID: "install-1") as NSDictionary,
                       ["installation_id": "install-1", "id": "p1", "outcome": "declined"])

        // One that didn't go sends the user to its panel, not a chat.
        let push: [AnyHashable: Any] = ["aps": ["alert": "x"], "conduit": ["type": "phone.changes"]]
        XCTAssertEqual(ApprovalNotifications.notSentRequest(.failed, approve: true, sessionID: "p1", push: push)?.content.body,
                       "Conduit couldn't reach Hermes in time. Tap to try again in Conduit.")
        XCTAssertEqual(ApprovalNotifications.notSentRequest(.notWaiting, approve: false, sessionID: "p1", push: push)?.content.body,
                       "Hermes wasn't waiting on it any more.")
    }

    func testAnAnsweredConfirmationsNotificationGoes() {
        let note = ReadChatHint.note(["type": "phone.changes", "profile": "coder", "dashboard_id": "D-1", "confirm": ["id": "p1"]])
        func answered(_ dashboard: String, _ profile: String, _ waiting: Set<String>) -> Bool {
            ReadChatHint.isAnsweredConfirm([ReadChatHint.userInfoKey: note], dashboardID: dashboard, profile: profile, waiting: waiting)
        }
        XCTAssertTrue(answered("d-1", "Coder", ["p2"]))
        XCTAssertFalse(answered("d-1", "coder", ["p1"]))
        XCTAssertFalse(answered("d-1", "default", []))
        XCTAssertFalse(answered("d-2", "coder", []))
        XCTAssertFalse(ReadChatHint.isAnsweredConfirm([:], dashboardID: "d-1", profile: "coder", waiting: []))
    }

    func testUnlabelledPushKeepsTheHostText() {
        // An older plugin, or a title that is content (a tool's prompt).
        let preview = NotificationCopy.preview(["title": "Head to the airport", "body": "Tap Go."])
        XCTAssertEqual(preview.title, "Head to the airport")
        XCTAssertEqual(preview.body, "Tap Go.")
        XCTAssertNil(NotificationCopy.preview([:]).title)
    }

    func testPhoneChangeLabels() {
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "phone.add_event", "title": "Hermes wants to add an event", "body": "Lunch, Fri 12:00",
        ]).title, "Hermes wants to add an event")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "phone.auto.set_timer"]).title,
                       "Hermes is starting a timer")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "phone.unknown", "title": "Host"]).title,
                       "Host", "an unknown label keeps the host's title")
    }

    /// An invite to a room from someone you've linked (Linked Rooms,
    /// notifier 0.105): who invited you to which room, from the room the
    /// host sealed, over the line that says what to do, in the App Language.
    func testRoomInviteNotificationCopy() {
        let generic = NotificationCopy.generic(for: "room.invite")
        XCTAssertEqual(generic.title, "Room invite", "the relay's generic copy for it")
        XCTAssertEqual(generic.body, "Someone you've linked with invited you to a room.")
        let room: [String: Any] = ["link": "lk1a2b3c4d5e6f", "id": "conduit-7f3e9a", "name": "Zoo trip", "from": "Furina"]
        let content: [String: Any] = [
            "title": "Furina invited you to Zoo trip", "title_label": "room.invite",
            "body": "Choose which of your agents join, or decline.", "room": room,
        ]
        XCTAssertEqual(NotificationCopy.preview(content).title, "Furina invited you to Zoo trip")
        XCTAssertEqual(NotificationCopy.preview(content).body, "Choose which of your agents join, or decline.")
        // A Link without a name: the host leaves `from` out.
        var unnamed = room
        unnamed.removeValue(forKey: "from")
        XCTAssertEqual(NotificationCopy.preview([
            "title": "Someone invited you to Zoo trip", "title_label": "room.invite", "room": unnamed,
        ]).title, "Someone invited you to Zoo trip")
        // No room's name to say: the host's title.
        XCTAssertEqual(NotificationCopy.preview([
            "title": "Furina invited you to Zoo trip", "title_label": "room.invite",
        ]).title, "Furina invited you to Zoo trip")

        standardDefaults.set("zh-Hans", forKey: AppLanguageStore.defaultsKey)
        XCTAssertEqual(NotificationCopy.generic(for: "room.invite").title, "群聊邀请")
        let chinese = NotificationCopy.preview(content)
        XCTAssertEqual(chinese.title, "Furina 邀请你加入 Zoo trip")
        XCTAssertEqual(chinese.body, "选择让你的哪些智能体加入，或者拒绝。")
    }

    func testCallLineComposesFromTheCall() {
        func line(_ call: [String: Any]) -> String? {
            NotificationCopy.preview([
                "title_label": "call.requested", "body": "host line", "call": call,
            ]).body
        }
        XCTAssertEqual(line(["kind": "done", "title": "Check the server"]), "“Check the server” finished.")
        XCTAssertEqual(line(["kind": "failed"]), "Your job failed.")
        XCTAssertEqual(line(["kind": "done", "reason": "The build is green"]), "The build is green")
        XCTAssertEqual(line(["kind": "approval", "reason": "Deploy now?"]), "Hermes needs your OK. Deploy now?")
        XCTAssertEqual(line(["kind": "question"]), "Hermes has a question for you.")
        XCTAssertEqual(line(["kind": "failed", "origin": "alert"]), "Hermes ran into a problem with your request.")
        XCTAssertEqual(line(["title": "No kind"]), "host line", "a call without an outcome keeps the host's line")
        XCTAssertEqual(line(["kind": "paused", "title": "Backup"]), "“Backup” ended.", "as HermesCallCopy.outcome says it")
        XCTAssertEqual(NotificationCopy.preview(["title_label": "call.requested"]).title,
                       "Hermes wants to talk")
    }

    /// Issue 2540: a call, and the generic copy, name the bot rather than
    /// Hermes, as the call's ring does; Hermes for a main bot nobody named.
    func testCallsAndTheGenericCopyNameTheBot() {
        let call: [String: Any] = [
            "title_label": "call.requested", "profile": "default", "profile_name": "Cortana",
            "call": ["kind": "question"],
        ]
        let preview = NotificationCopy.preview(call)
        XCTAssertEqual(preview.title, "Cortana wants to talk")
        XCTAssertNil(preview.subtitle, "the title names the bot already")
        XCTAssertEqual(preview.body, "Cortana has a question for you.")
        let names = NotificationCopy.chatNames(call.merging(["session_title": "Deploy"]) { $1 })
        XCTAssertEqual(names.title, "Cortana wants to talk · Deploy")
        XCTAssertNil(names.subtitle)
        XCTAssertEqual(NotificationCopy.preview(["title_label": "call.requested", "profile": "scout"]).title, "Scout wants to talk",
                       "a bot with no name by its profile, capitalized")
        let renamed = NotificationCopy.named(["profile": "default", "profile_name": "Cortana"], mainName: "Jarvis")
        XCTAssertEqual(NotificationCopy.botName(renamed), "Jarvis", "the name given the main bot in Conduit wins")
        XCTAssertEqual(NotificationCopy.botName(NotificationCopy.named(["profile": "default"], mainName: nil)), "Hermes")

        XCTAssertEqual(NotificationCopy.generic(for: "call.requested", name: "Cortana").title, "Cortana wants to talk")
        XCTAssertEqual(NotificationCopy.generic(for: "call.requested", name: "Cortana").body, "Tap to talk to Cortana.")
        XCTAssertEqual(NotificationCopy.generic(for: "response.ready", name: "Cortana").body, "Cortana has finished responding.")
        XCTAssertEqual(NotificationCopy.generic(for: "approval.needed", name: "Cortana").body, "Cortana is waiting for your approval.")
        XCTAssertEqual(NotificationCopy.generic(for: "phone.changes", name: "Cortana").title, "Cortana has a change for you")
        XCTAssertEqual(NotificationCopy.generic(for: "call.requested", name: "Hermes").title, "Hermes wants to talk")
        XCTAssertEqual(NotificationCopy.callLine(["kind": "failed", "origin": "alert"], name: "Cortana"),
                       "Cortana ran into a problem with your request.")
        standardDefaults.set("de", forKey: AppLanguageStore.defaultsKey)
        XCTAssertEqual(NotificationCopy.generic(for: "call.requested", name: "Cortana").title, "Cortana möchte sprechen")
    }

    // #1415: which profile a push came from, and Chat names.

    func testSubtitleNamesTheProfile() {
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Skills research",
            "profile": "segundo-cerebro", "profile_name": "Segundo Cérebro", "body": "Found five repos.",
        ]).subtitle, "Segundo Cérebro", "the bot's name over the id")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Skills research", "profile": "work",
        ]).subtitle, "Work", "an unnamed profile shows its id, capitalized as in Conduit")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Skills research", "profile": "work", "profile_name": "work",
        ]).subtitle, "Work", "a name that is only the id is capitalized too")
        XCTAssertEqual(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Skills research", "profile": "Work", "profile_name": "work",
        ]).subtitle, "Work", "in any case, as routing reads the id")
        XCTAssertNil(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Skills research", "profile": "default",
        ]).subtitle, "an unnamed default profile says nothing")
        XCTAssertNil(NotificationCopy.preview([
            "title_label": "response.ready", "profile": " Default ",
        ]).subtitle, "as routing reads it, trimmed and in any case")
        XCTAssertNil(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "Ada", "profile": "ada", "profile_name": "Ada",
        ]).subtitle, "a Bot Chat's title already names its bot")
        XCTAssertNil(NotificationCopy.preview([
            "title_label": "approval.needed", "session_title": "Ada", "profile_name": "Ada",
        ]).subtitle, "nor when the bot ends a joined title")
    }

    func testChatNamesKeepHermesWordsOut() {
        let names = NotificationCopy.chatNames([
            "title_label": "response.ready", "session_title": "Skills research",
            "profile": "segundo-cerebro", "profile_name": "Segundo Cérebro", "body": "Found five repos.",
        ])
        XCTAssertEqual(names.title, "Skills research")
        XCTAssertEqual(names.subtitle, "Segundo Cérebro")
        XCTAssertEqual(NotificationCopy.chatNames([
            "title_label": "approval.needed", "session_title": "Deploy",
        ]).title, "Approval needed · Deploy")
        XCTAssertNil(NotificationCopy.chatNames(["title": "Head to the airport", "profile": "work"]).title,
                     "an unlabelled host title may be content, so the generic title stays")
        XCTAssertEqual(NotificationCopy.chatNames(["title": "Head to the airport", "profile": "work"]).subtitle, "Work")
    }

    func testWrittenHeadlineIsOnlyInThePreviewCopy() {
        let content: [String: Any] = [
            "title_label": "response.ready", "session_title": "Planning ", "headline": "Report finished",
            "profile": "segundo-cerebro", "profile_name": "Segundo Cérebro", "body": "All 150 products analysed.",
        ]
        let preview = NotificationCopy.preview(content)
        XCTAssertEqual(preview.title, "Report finished")
        XCTAssertEqual(preview.subtitle, "Planning · Segundo Cérebro")
        XCTAssertEqual(preview.body, "All 150 products analysed.")
        XCTAssertEqual(NotificationCopy.chatNames(content).title, "Planning", "Chat names never shows Hermes' words")
        XCTAssertNil(NotificationCopy.preview(["title_label": "response.ready", "headline": "Done"]).subtitle)
    }

    func testBotChatSuffixIgnoresCase() {
        XCTAssertNil(NotificationCopy.preview([
            "title_label": "response.ready", "session_title": "ada ", "profile_name": "Ada",
        ]).subtitle)
    }

    /// The main bot goes by its Conduit name (Eric 2026-10-28).
    func testTheMainBotGoesByItsConduitName() {
        let botChat: [String: Any] = ["title_label": "response.ready", "session_title": "Hermes", "profile": "default", "body": "Done."]
        let renamed = NotificationCopy.preview(NotificationCopy.named(botChat, mainName: "Jarvis"))
        XCTAssertEqual(renamed.title, "Jarvis", "its Bot Chat is titled with the name given it in Conduit")
        XCTAssertNil(renamed.subtitle, "which the title already says")
        XCTAssertEqual(NotificationCopy.preview(NotificationCopy.named(botChat, mainName: nil)).title, "Hermes")
        XCTAssertEqual(NotificationCopy.preview(NotificationCopy.named(botChat, mainName: "Hermes")).title, "Hermes", "Conduit's own name is no rename")
        let older = ["title_label": "response.ready", "session_title": "Default", "profile": "default"]
        XCTAssertEqual(NotificationCopy.preview(NotificationCopy.named(older, mainName: nil)).title, "Hermes", "an older plugin's \"Default\"")

        let titled: [String: Any] = ["title_label": "approval.needed", "session_title": "Muse", "profile": "default", "profile_name": "Muse"]
        XCTAssertEqual(NotificationCopy.chatNames(NotificationCopy.named(titled, mainName: "Jarvis")).title, "Approval needed · Jarvis", "the Conduit name over the bot's")
        XCTAssertEqual(NotificationCopy.chatNames(NotificationCopy.named(titled, mainName: nil)).title, "Approval needed · Muse")

        let chat: [String: Any] = ["title_label": "response.ready", "session_title": "Groceries", "profile": "default"]
        let named = NotificationCopy.preview(NotificationCopy.named(chat, mainName: "Jarvis"))
        XCTAssertEqual(named.title, "Groceries", "another chat keeps its title")
        // A push carries no Bot Chat marker, so a chat titled only the bot's
        // name reads as its Bot Chat (an open gap in the feature map).
        let lookalike: [String: Any] = ["title_label": "response.ready", "session_title": "Hermes", "profile": "default"]
        XCTAssertEqual(NotificationCopy.named(lookalike, mainName: "Jarvis")["session_title"] as? String, "Jarvis")
        XCTAssertEqual(named.subtitle, "Jarvis", "and says which bot, as for a bot named in Hermes")
        XCTAssertNil(NotificationCopy.preview(NotificationCopy.named(chat, mainName: nil)).subtitle)
        let hostNamed: [String: Any] = ["title_label": "response.ready", "session_title": "Groceries", "profile": "default", "profile_name": "Hermes"]
        XCTAssertNil(NotificationCopy.preview(NotificationCopy.named(hostNamed, mainName: nil)).subtitle, "a host's \"Hermes\" is an unnamed main bot")
        XCTAssertEqual(NotificationCopy.preview(NotificationCopy.named(hostNamed, mainName: "Jarvis")).subtitle, "Jarvis")

        let other: [String: Any] = ["title_label": "response.ready", "session_title": "Hermes", "profile": "atlas"]
        XCTAssertEqual(NotificationCopy.named(other, mainName: "Jarvis")["session_title"] as? String, "Hermes", "only the main profile")
    }

    func testTheMainNameIsThePushsDashboards() {
        let one = UUID().uuidString, two = UUID().uuidString
        let names = [one: "Jarvis", two: "Home"]
        XCTAssertEqual(NotificationCopy.mainName(dashboardID: one, activeDashboardID: two, names: names), "Jarvis", "the key's dashboard")
        XCTAssertEqual(NotificationCopy.mainName(dashboardID: nil, activeDashboardID: two, names: names), "Home", "else the open one")
        XCTAssertEqual(NotificationCopy.mainName(dashboardID: one.lowercased(), activeDashboardID: nil, names: names), "Jarvis", "in any case")
        XCTAssertNil(NotificationCopy.mainName(dashboardID: UUID().uuidString, activeDashboardID: two, names: names), "a dashboard with no name")
        XCTAssertNil(NotificationCopy.mainName(dashboardID: nil, activeDashboardID: nil, names: names))
    }
}
