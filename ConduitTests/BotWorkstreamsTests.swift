import Combine
import SwiftUI
import UIKit
import XCTest

@testable import Conduit

/// Bot workstreams: the Work panel's list as the plugin's `/workstreams`
/// route gives it, and a Bot Chat's work tool calls as transcript cards.
/// An extension of BotModeTests, so the test plan gains no class.
extension BotModeTests {
    /// What one workstream passed on to another, and who chose to.
    func testAPassedOnFindingSaysFromWhomAndWhoChose() throws {
        func item(_ more: [String: Any]) throws -> BotWorkCoordination.Item {
            let row: [String: Any] = ["id": "E9", "kind": "passed", "ref": "W2", "from": "W1", "text": "Python is 3.14 now", "at": 1_798_000_000]
            return try XCTUnwrap(BotWorkCoordination.Item(row: row.merging(more) { _, new in new }))
        }
        let chosen = try item(["by": "model", "state": "delivered"])
        XCTAssertEqual(chosen.headline, "Passed from W1 to W2")
        XCTAssertEqual(chosen.stateText, "In its chat")
        XCTAssertEqual(chosen.passedBy, "The decision model chose to pass this on.")
        XCTAssertEqual(try item(["by": "model", "state": "waiting"]).stateText, "Not in its chat yet")
        let own = try item(["by": "worker", "state": ""])
        XCTAssertNil(own.stateText)
        XCTAssertEqual(own.passedBy, "W1 passed this on itself.")
        XCTAssertNil(try item(["kind": "sent", "state": "delivered"]).passedBy)
        XCTAssertFalse(chosen.canAnswer)
        XCTAssertEqual(try item(["kind": "flag", "ref": "W1"]).headline, "Noticed about W1")
        let unnamed = try item(["kind": "passed", "ref": "W2", "from": "", "by": "worker"])
        XCTAssertEqual(unnamed.headline, "Sent to W2")
        XCTAssertNil(unnamed.passedBy)
    }

    /// Its turn ended with nothing awaited: its bot reads it next, so it's
    /// neither Waiting nor a question for the user (Eric, 2026-12-24).
    func testWorkLeftForItsBotSaysSoAndOnlyThatWork() throws {
        func item(_ changes: [String: Any] = [:]) throws -> BotWorkItem {
            let row: [String: Any] = ["ref": "W1", "kind": "workstream", "status": "waiting", "session_id": "s", "assignment_state": "blocked"]
            return try XCTUnwrap(BotWorkItem(row: row.merging(changes) { $1 }))
        }
        let left = try item()
        XCTAssertEqual(left.statusText, AppLocalization.string("Bot will check", table: .bots))
        XCTAssertEqual(BotWorkLook.subtitle(left, botName: "Furina"), left.statusText)
        XCTAssertEqual(BotWorkLook.symbol(left), "eye")
        XCTAssertFalse(left.needsYou)
        XCTAssertTrue(left.isActive)
        let waiting = AppLocalization.string("Waiting", table: .bots)
        let others: [[String: Any]] = [["assignment_state": ""], ["status": "running", "assignment_state": "waiting"], ["status": "running", "assignment_state": "recovering"]]
        for other in others {
            XCTAssertEqual(try item(other).statusText, waiting)
            XCTAssertEqual(BotWorkLook.symbol(try item(other)), "hourglass")
        }
        XCTAssertEqual(try item(["status": "done"]).statusText, BotWorkItem.statusWord("done"))
        XCTAssertEqual(try item(["status": "interrupted"]).statusText, BotWorkItem.statusWord("interrupted"))
        XCTAssertEqual(try item(["closed": true]).statusText, AppLocalization.string("Resolved"))
        let ask = try item(["kind": "ask_out"])
        XCTAssertFalse(ask.isForItsBot)
        XCTAssertNotEqual(ask.statusText, left.statusText)
    }

    @MainActor
    func testUnconfirmedReportChangesTheLabelOnlyForWorkLeftForItsBot() async throws {
        let row: [String: Any] = [
            "ref": "W1", "kind": "workstream", "session_id": "worker", "status": "waiting",
            "assignment_state": "blocked", "actions": ["send"], "report_delivery_unconfirmed": true
        ]
        let data = try JSONSerialization.data(withJSONObject: ["ok": true, "policy": "strict", "work": [row]])
        let client = BotWorkstreamsClient(profile: "test", parameter: "conduit_profile") { path, method, body in
            XCTAssertEqual(path, BotWorkstreamsClient.path + "?conduit_profile=test")
            XCTAssertEqual(method, "GET")
            XCTAssertNil(body)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let snapshot = try await client.list()
        let report = try XCTUnwrap(snapshot.item(forSession: ["worker"]))
        XCTAssertEqual(report.statusText, AppLocalization.string("Delivery unconfirmed", table: .bots))
        XCTAssertEqual(report.titleStatus, report.statusText)
        XCTAssertEqual(BotWorkLook.subtitle(report, botName: "Test"), report.statusText)
        XCTAssertTrue(report.isActive)
        XCTAssertFalse(report.needsYou)
        XCTAssertEqual(report.actions, [.send])
        XCTAssertNil(report.approval)
        XCTAssertEqual(snapshot.needsYouCount, 0)

        var prior = row
        prior.removeValue(forKey: "report_delivery_unconfirmed")
        let pending = try XCTUnwrap(BotWorkItem(row: prior))
        XCTAssertEqual(pending.statusText, AppLocalization.string("Bot will check", table: .bots))
        for value: Any in [false, "true", NSNumber(value: 1), NSNull()] {
            prior["report_delivery_unconfirmed"] = value
            XCTAssertEqual(BotWorkItem(row: prior)?.statusText, pending.statusText)
        }
        let others: [[String: Any]] = [
            ["closed": true], ["status": "done"], ["screen_ask": "Sign in"], ["kind": "ask_out"],
            ["assignment_state": ""], ["status": "running", "assignment_state": "waiting"]
        ]
        for change in others {
            var flagged = row.merging(change) { $1 }
            let item = try XCTUnwrap(BotWorkItem(row: flagged))
            flagged.removeValue(forKey: "report_delivery_unconfirmed")
            XCTAssertEqual(item.statusText, BotWorkItem(row: flagged)?.statusText)
        }
    }

    @MainActor
    func testARefusedReportNoticeIsSentAgainByTheNoticeItsCardShowed() async throws {
        let row: [String: Any] = [
            "ref": "W1", "kind": "workstream", "session_id": "worker", "status": "waiting",
            "assignment_state": "blocked", "report_delivery_unconfirmed": true,
            "actions": ["send", "retry_notification"], "notification": ["state": "refused", "id": "n1"]
        ]
        let item = try XCTUnwrap(BotWorkItem(row: row))
        XCTAssertEqual(item.retryNoticeID, "n1")
        XCTAssertFalse(item.needsYou)
        var sent: [(String, String, [String: Any]?)] = []
        let client = BotWorkstreamsClient(profile: "test", parameter: "conduit_profile") { path, method, body in
            sent.append((path, method, body))
            return ["ok": true, "work": row.merging(["actions": ["send"]]) { $1 }]
        }
        let updated = try await client.act(ref: "W1", action: .retryNotification, noticeID: item.retryNoticeID)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0, BotWorkstreamsClient.path + "/W1/retry_notification?conduit_profile=test")
        XCTAssertEqual(sent.first?.1, "POST")
        XCTAssertEqual(sent.first?.2 as? [String: String], ["notification_id": "n1"])
        XCTAssertNotNil(updated)
        XCTAssertNil(updated?.retryNoticeID)
        // Unanswered, it points to the Bot Chat, where the notice goes, and not to the work's own chat.
        let lost = URLError(.timedOut)
        XCTAssertNotEqual(AppState.workstreamActRefusal(lost, action: .retryNotification), AppState.workstreamActRefusal(lost, action: .send))
        XCTAssertEqual(AppState.workstreamActRefusal(lost, action: .send), AppState.workstreamActRefusal(lost))

        // An older plugin, a notice without its id, one no longer offered, work put away, and an ask offer none.
        let others: [[String: Any]] = [
            ["actions": ["send"]], ["notification": ["state": "refused"]], ["notification": NSNull()],
            ["closed": true], ["kind": "ask_out"]
        ]
        for change in others {
            XCTAssertNil(try XCTUnwrap(BotWorkItem(row: row.merging(change) { $1 })).retryNoticeID)
        }
    }

    /// A tap on the card's button carries the notice it showed; another
    /// action on the same card carries none. Unanswered, it names the Bot Chat.
    @MainActor
    func testRetryNotificationSendsTheCardsOwnNotice() async throws {
        let suite = "BotWorkstreamsRetryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.isConnected = true
        var response = workResponse()
        var rows = try XCTUnwrap(response["work"] as? [[String: Any]])
        let index = try XCTUnwrap(rows.firstIndex { $0["ref"] as? String == "W1" })
        rows[index].merge([
            "status": "waiting", "assignment_state": "blocked", "report_delivery_unconfirmed": true,
            "actions": ["send", "stop", "retry_notification"], "notification": ["state": "refused", "id": "n1"]
        ]) { $1 }
        response["work"] = rows
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        appState.botWork.set(snapshot)
        let item = try XCTUnwrap(snapshot.items.first { $0.ref == "W1" })

        for (action, sent) in [(BotWorkItem.Action.retryNotification, ["notification_id": "n1"]), (.stop, [:])] {
            let count = held.requests(method: "POST").count
            let tap = Task { await appState.actOnWorkstream(item, profile: "furina", action: action) }
            try await held.waitForRequests(count + 1, method: "POST")
            let request = try XCTUnwrap(held.requests(method: "POST").last)
            XCTAssertTrue(request.path.hasSuffix("/W1/\(action.rawValue)"), request.path)
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: String]
            XCTAssertEqual(body, sent)
            try await held.answer(["detail": "Gateway timeout"], status: 504, toMethod: "POST")
            let done = await tap.value
            XCTAssertFalse(done)
            XCTAssertEqual(appState.botWork.refusal("furina"),
                           AppState.workstreamActRefusal(URLError(.timedOut), action: action))
        }
    }

    private func workResponse() -> [String: Any] {
        [
            "ok": true, "policy": "strict", "bot": "Furina", "bot_chat": "botchat",
            "counts": ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1],
            "work": [
                ["ref": "W1", "kind": "workstream", "status": "running", "title": "Login bug",
                 "session_id": "20261101_w1", "updated_at": 1_800_000_000.0, "closed": false,
                 "checklist": [["step": "Read the logs", "state": "done"], ["step": "Time DNS", "state": "doing"]],
                 "step": "terminal: command: dig", "uncertain": false, "actions": ["send", "stop"]],
                ["ref": "W2", "kind": "workstream", "status": "interrupted", "title": "Deploy",
                 "session_id": "20261101_w2", "error": "stopped by a restart during terminal: ./deploy.sh",
                 "uncertain": true, "actions": ["check", "continue", "stop", "send"]],
                ["ref": "A1", "kind": "ask_out", "status": "waiting", "title": "Calendar", "bot": "Nahida",
                 "actions": []],
                ["ref": "W3", "kind": "workstream", "status": "done", "title": "Disk", "closed": true,
                 "session_id": "20261101_w3", "result": "12% free", "actions": ["send"]],
                ["ref": "", "kind": "workstream"],
            ],
        ]
    }

    /// The body of the newest Edit Bot > Work settings save, checked to be
    /// the settings route for `profile`.
    @MainActor
    private func workSettingsPostBody(_ held: HeldDashboardRequests, profile: String) throws -> [String: Any] {
        let sent = try XCTUnwrap(held.requests(method: "POST").last)
        XCTAssertEqual(sent.path, BotWorkSettingsClient.path)
        XCTAssertEqual(sent.query, "\(DashboardPath.conduitProfileParameter)=\(profile)")
        let data = try XCTUnwrap(sent.body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A card that finishes is the same row under its new heading, so the
    /// Work panel's list moves it there instead of drawing another.
    @MainActor
    func testACardKeepsItsRowWhenItChangesSection() throws {
        var response = workResponse()
        let before = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(
            BotWorkPanel.lines(before).map(\.id),
            ["heading:active", "card:W2", "card:W1", "card:A1", "heading:recent", "card:W3"]
        )
        var rows = try XCTUnwrap(response["work"] as? [[String: Any]])
        rows[0]["status"] = "done"
        response["work"] = rows
        let after = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(
            BotWorkPanel.lines(after).map(\.id),
            ["heading:active", "card:W2", "card:A1", "heading:recent", "card:W1", "card:W3"]
        )

        // Pinned, it's still the same row.
        rows[1]["pinned"] = true
        response["work"] = rows
        XCTAssertEqual(
            BotWorkPanel.lines(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))).map(\.id),
            ["heading:pinned", "card:W2", "heading:active", "card:A1", "heading:recent", "card:W1", "card:W3"]
        )
        rows[1]["pinned"] = false

        // The same rows with Show all open, past the three it shows folded.
        response["work"] = rows + (4...6).map {
            ["ref": "W\($0)", "kind": "workstream", "status": "done", "title": "Old \($0)", "session_id": "s\($0)", "actions": []]
        }
        let many = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(many.recent.count, 5)
        let folded = BotWorkPanel.lines(many).map(\.id)
        let all = BotWorkPanel.lines(many, allRecent: true).map(\.id)
        XCTAssertEqual(all.count, folded.count + 2)
        XCTAssertEqual(Array(all.prefix(folded.count)), folded)
    }

    func testWorkPanelReadsTheBotsWork() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertTrue(snapshot.isOn)
        XCTAssertEqual(snapshot.botName, "Furina")
        XCTAssertEqual(snapshot.items.map(\.ref), ["W1", "W2", "A1", "W3"])
        XCTAssertEqual(snapshot.active.map(\.ref), ["W2", "W1", "A1"])  // what waits on the user comes first
        XCTAssertEqual(snapshot.recent.map(\.ref), ["W3"])
        XCTAssertEqual(snapshot.sessionIDs, ["20261101_w1", "20261101_w2", "20261101_w3"])
        let running = snapshot.items[0]
        XCTAssertEqual(running.doing, "Time DNS")
        XCTAssertEqual(running.doneCount, 1)
        XCTAssertEqual(running.actions, [.send, .stop])
        let cutOff = snapshot.items[1]
        XCTAssertTrue(cutOff.needsYou && cutOff.isUncertain)
        XCTAssertEqual(cutOff.actions, [.check, .continue, .stop, .send])
        XCTAssertEqual(snapshot.items[2].kind, .askOut)
        XCTAssertEqual(snapshot.items[2].otherBot, "Nahida")
        XCTAssertEqual(snapshot.item(forSession: ["20261101_w2"])?.ref, "W2")
        XCTAssertNotNil(snapshot.stripText)
    }

    /// Bots Home with one or two bots (Eric, 2026-11-15): a lone bot shows
    /// its open work, what waits on the user first, three at most; two bots
    /// side by side, except at accessibility sizes; three or more the grid.
    /// Bots Home's last reply re-reads on the open chat's newest reply row
    /// with text (issue 2519): a tool row, a steer or an empty reply row
    /// after it changes nothing; its text replaced under its id does.
    func testBotsHomeLastReplyFollowsTheNewestReplyRow() {
        let reply = ChatMessage(id: "r1", role: .assistant, content: "The build is green.", timestamp: "1")
        let key = BotLastReply.replyKey([reply])
        XCTAssertFalse(key.isEmpty)
        let trailing = [
            reply,
            ChatMessage(id: "t1", role: .tool, content: "", timestamp: "2"),
            ChatMessage(id: "s1", role: .user, content: "and the tests?", timestamp: "3"),
            ChatMessage(id: "e1", role: .assistant, content: "  ", timestamp: "4"),
        ]
        XCTAssertEqual(BotLastReply.replyKey(trailing), key, "rows after the reply leave it as it was")
        var edited = trailing
        edited[0] = ChatMessage(id: "r1", role: .assistant, content: "The build is red.", timestamp: "1")
        XCTAssertNotEqual(BotLastReply.replyKey(edited), key, "a reply replaced under its id is read again")
        XCTAssertEqual(BotLastReply.replyKey([]), "")
    }

    /// Behind another tab or a pushed chat, Bots Home's key doesn't read the
    /// open chat's transcript, which is observed past the tab's hold, so a
    /// reply there redraws nothing (issue 828).
    func testBotsHomeLastReplyReadsTheTranscriptOnlyWhileShown() {
        let reply = ChatMessage(id: "r1", role: .assistant, content: "Done.", timestamp: "1")
        var reads = 0
        func messages() -> [ChatMessage] { reads += 1; return [reply] }
        XCTAssertEqual(BotLastReply.openTail(isShown: false, isOpen: true, messages: messages()), "")
        XCTAssertEqual(BotLastReply.openTail(isShown: true, isOpen: false, messages: messages()), "")
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(BotLastReply.openTail(isShown: true, isOpen: true, messages: messages()), BotLastReply.replyKey([reply]))
        XCTAssertEqual(reads, 1)
    }

    func testBotsHomeWithFewBots() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertEqual(BotsHomeWork.preview(snapshot).map(\.ref), ["W2", "W1", "A1"])
        XCTAssertEqual(BotsHomeWork.preview(nil), [])
        // Three at most, what waits on the user first.
        var moreResponse = workResponse()
        var rows = try XCTUnwrap(moreResponse["work"] as? [[String: Any]])
        rows.append(["ref": "W4", "kind": "workstream", "status": "ready", "title": "Notes",
                     "session_id": "20261101_w4", "actions": ["send"]])
        moreResponse["work"] = rows
        let more = try XCTUnwrap(BotWorkSnapshot(response: moreResponse, profile: "furina"))
        XCTAssertEqual(more.active.count, 4)
        XCTAssertEqual(BotsHomeWork.preview(more).map(\.ref), ["W2", "W1", "A1"])
        let off = BotWorkSnapshot(response: ["ok": true, "policy": "off", "work": []], profile: "furina")
        XCTAssertEqual(BotsHomeWork.preview(off), [])
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: false), .solo)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: true), .solo)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: false), .pair)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: true), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 3, accessibilitySize: false), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 0, accessibilitySize: false), .grid)
        // Another combined dashboard's bots join the grid: one or two give way.
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: false, othersShown: true), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: false, othersShown: true), .grid)
        // The grid and the list decide it alike (issue 4478): a category
        // heading or another dashboard's bots give way to the grid, so the
        // list keeps a lone bot's work only where the grid shows it large.
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: false, containsOther: false, hasCategories: false), .solo)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: true, containsOther: false, hasCategories: false), .solo)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: false, containsOther: false, hasCategories: true), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 1, accessibilitySize: false, containsOther: true, hasCategories: false), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: false, containsOther: false, hasCategories: false), .pair)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: false, containsOther: false, hasCategories: true), .grid)
        XCTAssertEqual(BotsHomeLayout.of(visibleBots: 2, accessibilitySize: false, containsOther: true, hasCategories: false), .grid)
        // The grid's faces step down as bots are added (1b), four across
        // from five (issue 3845).
        let steps = [3, 4, 5, 9, 10, 12, 13, 16].map { BotPortraitStep.of(count: $0) }
        XCTAssertEqual(steps.map(\.columns), [2, 2, 4, 4, 4, 4, 4, 4])
        XCTAssertEqual(steps.map(\.portrait), [112, 112, 64, 64, 64, 64, 60, 60])
        // Pinned bots get a band of larger faces over the rest (issue 3728),
        // only while some but not all are pinned; both keep the one order.
        let pins = [("a", true), ("b", false), ("c", true), ("d", false)]
        let band = BotsHomePinnedBand.split(pins) { $0.1 }
        XCTAssertEqual(band?.pinned.map(\.0), ["a", "c"])
        XCTAssertEqual(band?.rest.map(\.0), ["b", "d"])
        XCTAssertNil(BotsHomePinnedBand.split(pins.map { ($0.0, false) }) { $0.1 })
        XCTAssertNil(BotsHomePinnedBand.split(pins.map { ($0.0, true) }) { $0.1 })
        XCTAssertEqual(BotsHomePinnedBand.step, BotPortraitStep(columns: 4, portrait: 68))
        XCTAssertEqual(BotsHomePinnedBand.restStep, BotPortraitStep(columns: 4, portrait: 60))
        // A combined group's category grids (issue 3743): shared order
        // [A, B, C] with A and C under one heading, B under another. Each
        // grid steps among its own bots, so Move Earlier on C lands on A.
        let heading = ["A", "C"]
        XCTAssertEqual(BotsHomePinnedBand.neighbour(of: "C", by: -1, in: heading), "A")
        XCTAssertNil(BotsHomePinnedBand.neighbour(of: "C", by: 1, in: heading))
        XCTAssertNil(BotsHomePinnedBand.neighbour(of: "B", by: -1, in: ["B"]))
        // A bot the grid doesn't draw (a pinned one, in the band) has no step there.
        XCTAssertNil(BotsHomePinnedBand.neighbour(of: "P", by: 1, in: ["A", "C"]))
        XCTAssertNil(BotsHomeWork.lastActiveLabel(nil))
        XCTAssertNil(BotsHomeWork.lastActiveLabel(0))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // Seconds and milliseconds read as the same moment.
        XCTAssertEqual(BotsHomeWork.lastActiveLabel(1_799_999_400, now: now),
                       BotsHomeWork.lastActiveLabel(1_799_999_400_000, now: now))
    }

    /// Bots Home's list view (issue 3845): the remembered choice reads an
    /// unknown value as the grid, and a row's time reads as a chat list's.
    /// Issue 4023: a portrait's name breaks only between words, so its
    /// ideal width is its widest word's, and it steps down four text styles.
    func testAPortraitsNameBreaksOnlyBetweenWords() {
        XCTAssertEqual(BotPortraitName.wordPerLine("Archimedes"), "Archimedes")
        XCTAssertEqual(BotPortraitName.wordPerLine("Big  Al Bot"), "Big\nAl\nBot")
        XCTAssertEqual(BotPortraitName.wordPerLine("Research-assistant"), "Research-\nassistant")
        // A no-break space keeps its words together, as the line breaker does.
        XCTAssertEqual(BotPortraitName.wordPerLine("Al\u{00A0}Bot"), "Al\u{00A0}Bot")
        // Other spaces it breaks at still split: an em space, an ideographic space.
        XCTAssertEqual(BotPortraitName.wordPerLine("Al\u{2003}Bot\u{3000}Two"), "Al\nBot\nTwo")
        XCTAssertEqual(BotPortraitName.fonts(large: false).count, 4)
        XCTAssertEqual(BotPortraitName.fonts(large: true).count, 4)
        XCTAssertEqual(BotPortraitName.fonts(large: false).first, .subheadline.weight(.semibold))
    }

    func testBotsHomeListLayoutAndTime() throws {
        XCTAssertEqual(BotsHomeLayoutChoice.stored("list"), .list)
        XCTAssertEqual(BotsHomeLayoutChoice.stored("grid"), .grid)
        XCTAssertEqual(BotsHomeLayoutChoice.stored(""), .grid)
        XCTAssertEqual(BotsHomeLayoutChoice.stored("cards"), .grid)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        // Wednesday 2026-12-02, 15:00 UTC.
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15)))
        func label(_ secondsAgo: TimeInterval) -> String {
            BotsHomeListTime.label(now.addingTimeInterval(-secondsAgo), now: now, calendar: calendar, locale: locale)
        }
        XCTAssertEqual(label(20), AppLocalization.string("now"))
        // DateComponentsFormatter's .abbreviated style in English is "14m"
        // and "3h" (.short is "14 min"), as KanbanV2Tests' durations hold.
        XCTAssertEqual(label(14 * 60), "14m")
        XCTAssertEqual(label(3 * 3600), "3h")
        // Tuesday evening: yesterday, then a weekday, then the date.
        XCTAssertEqual(label(20 * 3600), ChatListSection.yesterday.title)
        XCTAssertEqual(label(3 * 86_400), "Sun")
        XCTAssertEqual(label(10 * 86_400), "11/22")
        // Seconds and milliseconds read as the same moment; none unset.
        XCTAssertEqual(BotsHomeListTime.date(lastActive: 1_800_000_000),
                       BotsHomeListTime.date(lastActive: 1_800_000_000_000))
        XCTAssertNil(BotsHomeListTime.date(lastActive: nil))
        XCTAssertNil(BotsHomeListTime.date(lastActive: 0))
    }

    func testWorkPanelRefusesAnAnswerThatIsntAList() {
        XCTAssertNil(BotWorkSnapshot(response: ["ok": false], profile: "furina"))
        XCTAssertNil(BotWorkSnapshot(response: ["ok": true], profile: "furina"))
        let off = BotWorkSnapshot(response: ["ok": true, "policy": "off", "work": []], profile: "furina")
        XCTAssertEqual(off?.isOn, false)
        XCTAssertNil(off?.stripText)
    }

    private func barRow(_ ref: String, _ status: String, at: Double = 0, _ more: [String: Any] = [:]) -> [String: Any] {
        ["ref": ref, "kind": "workstream", "status": status, "title": "Task \(ref)", "session_id": "s-\(ref)", "updated_at": at]
            .merging(more) { $1 }
    }

    private func barRefs(_ rows: [[String: Any]], open: String? = nil) -> [String] {
        let items = rows.compactMap(BotWorkItem.init(row:))
        return BotWorkBarList.items(items, open: items.first { $0.ref == open }).map(\.ref)
    }

    /// The bar over a bot's composer (Eric 2026-12-23): what waits on the
    /// user, what runs, then the last finished, three names at least.
    func testTheWorkBarListsWhatRunsThenTheLastFinished() {
        // Nothing running, as most bots are most of the time: it stays, with
        // the last three finished. Old work left ready doesn't crowd them out.
        let quiet = (1...6).map { barRow("W\($0)", $0 % 2 == 0 ? "ready" : "done", at: Double($0)) }
        XCTAssertEqual(barRefs(quiet), ["W6", "W5", "W4"])
        XCTAssertEqual(barRefs(quiet, open: "W1"), ["W6", "W5", "W4", "W1"], "an old one opened joins them")
        XCTAssertEqual(barRefs(quiet, open: "W5"), ["W6", "W5", "W4"])
        XCTAssertEqual(barRefs(quiet + [barRow("W9", "running")]), ["W9", "W6", "W5"])
        XCTAssertEqual(barRefs(quiet + [barRow("W7", "done", ["pinned": true])]), ["W7", "W6", "W5"], "a pin keeps its place")
        let busy = [barRow("W9", "running", at: 1), barRow("W12", "running", at: 99),
                    barRow("W10", "needs_you", at: 5), barRow("W11", "waiting", at: 7)]
        XCTAssertEqual(barRefs(quiet + busy), ["W10", "W12", "W11", "W9"], "the user's first, then the newest started")
        // A job at its next step was changed last, and no name moves.
        let moved = [barRow("W9", "running", at: 500)] + busy.dropFirst()
        XCTAssertEqual(barRefs(quiet + moved), barRefs(quiet + busy))
        // Only workstreams with a chat to open, and none of a call's jobs.
        XCTAssertEqual(barRefs([
            barRow("W1", "running", ["session_id": ""]), barRow("A2", "waiting", ["kind": "ask_out"]),
            barRow("W3", "running", ["from_call": "phone"]), barRow("W4", "running", ["closed": true]),
        ]), [])
        XCTAssertEqual(barRefs([barRow("W4", "done", ["closed": true])], open: "W4"), ["W4"], "a resolved one, while it's open")
        XCTAssertEqual(barRefs([]), [])
    }

    /// All says what waits on the user that the bar has no name for: a
    /// question the bot asked in its chat.
    func testTheWorkBarSaysWhatWaitsElsewhere() {
        let shown = [barRow("W1", "needs_you"), barRow("W2", "running")].compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkBarList.waitingElsewhere(needsYouCount: 3, shown: shown), 2)
        XCTAssertEqual(BotWorkBarList.waitingElsewhere(needsYouCount: 1, shown: shown), 0)
        XCTAssertEqual(BotWorkBarList.waitingElsewhere(needsYouCount: 0, shown: shown), 0)
    }

    func testTheWorkBarsNamesAreALongTitlesFirstPart() {
        XCTAssertEqual(BotWorkBarList.shortName("Login bug"), "Login bug")
        XCTAssertEqual(BotWorkBarList.shortName("Contributor fixes: session titles, dictation"), "Contributor fixes")
        XCTAssertEqual(BotWorkBarList.shortName("Conduit build 297 - opens the 2.7.0 train"), "Conduit build 297")
        XCTAssertEqual(BotWorkBarList.shortName("Guest access, Classic calls and dashboards"), "Guest access")
        XCTAssertEqual(BotWorkBarList.shortName("Conduit: rebuild the sidebar and the search"),
                       "Conduit: rebuild the sidebar and the search", "one short word could be any of its work")
        XCTAssertEqual(BotWorkBarList.shortName("Submit Conduit-chan for unlisted Devvit review"),
                       "Submit Conduit-chan for unlisted Devvit review", "a hyphen isn't a dash")
        // Two that would look the same, cut to a name's width, go by number.
        let alike = [barRow("W1", "done", ["title": "Release notes: the iPhone app this week"]),
                     barRow("W2", "done", ["title": "Release notes: the computer app this week"]),
                     barRow("W4", "done", ["title": "Submit Conduit-chan for unlisted Devvit review"]),
                     barRow("W5", "done", ["title": "submit Conduit-chan for listed review"]),
                     barRow("W6", "done", ["title": "Login bug"])]
            .compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkBarList.names(alike), [
            "W1": "W1 · Release notes", "W2": "W2 · Release notes",
            "W4": "W4 · Submit Conduit-chan for unlisted Devvit review", "W5": "W5 · submit Conduit-chan for listed review",
            "W6": "Login bug"
        ])
        XCTAssertEqual(BotWorkBarList.names([alike[0]])["W1"], "Release notes")
        // One of the bot's that isn't in the bar could be taken for it too,
        // so it has the same name without the other beside it.
        XCTAssertEqual(BotWorkBarList.names([alike[0]], among: alike), ["W1": "W1 · Release notes"])
        let away = [barRow("W2", "done", ["title": "Release notes: the computer app this week", "closed": true])]
            .compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkBarList.names([alike[0]], among: [alike[0]] + away), ["W1": "Release notes"], "that one was put away")
        // An untitled hand-off reads by its goal, as in the Work panel.
        let untitled = [barRow("W3", "running", ["title": "", "goal": "Tidy the notes"])].compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkBarList.names(untitled)["W3"], "Tidy the notes")
    }

    /// The bar's row starts on a name, with the open workstream whole, and
    /// is never left half empty beside it.
    func testTheWorkBarsRowStartsOnANameAndFills() {
        func start(_ widths: [CGFloat], _ open: Int?, _ room: CGFloat) -> BotWorkBarList.Start {
            BotWorkBarList.start(widths: widths, open: open, room: room, shortest: 60)
        }
        XCTAssertEqual(start([80, 90, 100], 2, 300), .init(), "all fit: it stays put")
        XCTAssertEqual(start([110, 90, 115], 1, 212), .init(), "in reach beside the first")
        XCTAssertEqual(start([110, 90, 115], 2, 212), .init(first: 1, tail: 7), "from the second, whole")
        XCTAssertEqual(start([110, 120, 115], 2, 212), .init(first: 1, cut: 97), "the one before fills the gap, cut")
        XCTAssertEqual(start([110, 150, 90, 40], 2, 230), .init(first: 1, cut: 100), "with names after it too")
        XCTAssertEqual(start([110, 150, 90, 200], 2, 230), .init(first: 2), "the next one fills it")
        XCTAssertEqual(start([110, 120, 160], 2, 212), .init(first: 2, tail: 52), "too little to know a name by")
        XCTAssertEqual(start([110, 90, 250], 2, 212), .init(first: 2), "wider than the row: itself first")
        XCTAssertEqual(start([110, 90, 115], nil, 212), .init(), "in the Bot Chat")
        XCTAssertEqual(start([110], 4, 50), .init())
        // Not measured yet: it starts at the front, so the measured answer
        // is a change even when only the open one fits.
        XCTAssertEqual(start([0, 0, 0], 2, -12), .init())
        XCTAssertEqual(start([110, 90, 115], 2, 120), .init(first: 2, tail: 5))
    }

    /// The bar goes while someone types and comes back on the workstream
    /// they're in, not on the first name with that one out of sight.
    @MainActor
    func testTheWorkBarComesBackOnTheOpenWorkstream() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Herta", "bot_chat": "botchat",
            "counts": ["working": 1, "needs_you": 1, "ready": 1, "waiting": 0],
            "work": [
                barRow("W5", "needs_you", at: 9, ["title": "Faster startup"]), barRow("W6", "running", at: 8, ["title": "Login bug"]),
                barRow("W4", "ready", at: 7, ["title": "Release notes"]), barRow("W3", "done", at: 6, ["title": "Tidy the inbox"]),
            ],
        ], profile: "herta")))
        let typing = WorkBarTyping()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 300)
        window.rootViewController = UIHostingController(rootView: WorkBarHost(
            typing: typing, appState: appState,
            place: BotWorkPlace(profile: "herta", openSession: "s-W3", farDashboardID: nil, botName: "Herta", picture: nil)
        ))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func row(in view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap { row(in: $0) }.first
        }
        /// At its end, where the open one, the last, is whole.
        func isOnTheOpenOne() -> Bool {
            guard let names = row(in: window), names.contentOffset.x > 1 else { return false }
            return abs(names.contentOffset.x + names.bounds.width - names.contentSize.width) < 1
        }
        func settle(until done: @MainActor () -> Bool) {
            let end = Date().addingTimeInterval(3)
            while !done(), Date() < end {
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        settle(until: isOnTheOpenOne)
        XCTAssertTrue(isOnTheOpenOne(), "opened on it")
        typing.isTyping = true
        settle(until: { row(in: window) == nil })
        XCTAssertNil(row(in: window), "gone while words are typed")
        typing.isTyping = false
        settle(until: isOnTheOpenOne)
        XCTAssertTrue(isOnTheOpenOne(), "back on it, not on the first name")
    }

    /// On a phone the bar steps aside while words are typed; a wide window
    /// has the room.
    func testTheWorkBarStepsAsideWhileTypingOnAPhone() {
        XCTAssertTrue(ChatView.showsWorkBar(composerTyping: false, hasRoom: false))
        XCTAssertFalse(ChatView.showsWorkBar(composerTyping: true, hasRoom: false))
        XCTAssertTrue(ChatView.showsWorkBar(composerTyping: true, hasRoom: true))
    }

    /// The bar stands where the transcript is: a Bot Chat, a workstream of
    /// its bot, and nowhere in an ordinary chat or without workstreams.
    @MainActor
    func testTheWorkBarStandsWhereTheTranscriptIs() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        appState.botChatSessionProfiles["botchat"] = "furina"
        appState.activeSessionId = "botchat"
        XCTAssertNil(appState.botWorkPlace, "a host without workstreams")
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [BotWorkstreamsClient.capability]))
        XCTAssertEqual(appState.botWorkPlace?.profile, "furina")
        XCTAssertNil(appState.botWorkPlace?.openSession, "Main")
        XCTAssertEqual(appState.botWorkPlace?.botName, "Furina")
        appState.activeSessionId = "20261101_w1"
        XCTAssertEqual(appState.botWorkPlace?.profile, "furina")
        XCTAssertEqual(appState.botWorkPlace?.openSession, "20261101_w1")
        appState.activeSessionId = "20261101_plain"
        XCTAssertNil(appState.botWorkPlace)
        appState.activeSessionId = nil
    }

    /// The Chats search finds a bot's workstreams by name or number; not a
    /// call's job, which has its own chat, or one with no chat to open.
    func testTheSearchFindsWorkstreamsByName() throws {
        let items = [barRow("W1", "running", ["title": "Login bug"]), barRow("W12", "done", ["title": "Café notes"]),
                     barRow("W3", "running", ["title": "Login call", "from_call": "phone"]),
                     barRow("A4", "waiting", ["title": "Login ask", "kind": "ask_out"]),
                     barRow("W5", "starting", ["title": "Login later", "session_id": ""])]
            .compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkSearch.named(items, query: "login ").map(\.ref), ["W1"])
        XCTAssertEqual(BotWorkSearch.named(items, query: "cafe").map(\.ref), ["W12"], "without its accent")
        XCTAssertEqual(BotWorkSearch.named(items, query: "w12").map(\.ref), ["W12"])
        XCTAssertEqual(BotWorkSearch.named(items, query: "  "), [])
        // What runs keeps its place as it moves on, over the last finished.
        let order = [barRow("W1", "running", at: 90), barRow("W2", "waiting", at: 5), barRow("W3", "done", at: 7), barRow("W4", "ready", at: 6)]
            .compactMap(BotWorkItem.init(row:))
        XCTAssertEqual(BotWorkSearch.named(order, query: "task").map(\.ref), ["W2", "W1", "W3", "W4"])
        // Hermes' name for its chat ends in a code nobody typed.
        XCTAssertEqual(BotWorkSearch.name(fromChat: "Login bug · 6e69f0b9322f"), "Login bug")
        XCTAssertEqual(BotWorkSearch.name(fromChat: "Login bug · part two"), "Login bug · part two")
    }

    /// A message found in a workstream shows as that workstream, a resolved
    /// one known only by its chat too; a chat's match stays a chat's.
    @MainActor
    func testAMessageMatchInAWorkstreamShowsAsIt() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var response = workResponse()
        response["workstream_sessions"] = ["20261101_w1", "20261101_w2", "20261101_w3", "20261101_w9"]
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")))
        func found(_ id: String, _ title: String, root: String? = nil, in profile: String? = "furina") -> BotWorkMatch? {
            var hit = SessionContentSearchHit(sessionID: id, lineageRootID: root, title: title,
                                              snippet: SessionSearchSnippet(runs: []), lastActive: nil, isArchived: false)
            hit.profile = profile
            return appState.workstream(of: SessionContentSearchRow(hit: hit, session: nil))
        }
        let open = try XCTUnwrap(found("20261101_w1", "Login bug · 6e69f0b9322f"))
        XCTAssertEqual(open.title, "Login bug")
        XCTAssertEqual(open.place, "Furina · W1")
        XCTAssertEqual(open.profile, "furina")
        XCTAssertEqual(found("compacted", "Login bug", root: "20261101_w1")?.sessionID, "20261101_w1", "by its first chat's id")
        let resolved = try XCTUnwrap(found("20261101_w9", "Old job · 91065264efe7"))
        XCTAssertEqual(resolved.title, "Old job")
        XCTAssertEqual(resolved.place, "Furina")
        XCTAssertEqual(resolved.sessionID, "20261101_w9")
        XCTAssertNil(found("20261101_plain", "A chat"))
        // Two profiles can hold the same chat id: another's is a chat there.
        XCTAssertNil(found("20261101_w1", "A chat", in: "atlas"))
        XCTAssertNil(found("20261101_w9", "A chat", in: "atlas"), "nor by the list of every workstream's chat")
        XCTAssertNil(found("20261101_w1", "A chat", in: nil), "found in the profile in use, which isn't its bot's")
        // By name, only the bots whose chats the list is searching.
        XCTAssertEqual(appState.workstreams(named: "login"), [], "another bot's profile is shown")
        appState.activeProfile = "furina"
        XCTAssertEqual(found("20261101_w1", "Login bug", in: nil)?.place, "Furina · W1")
        XCTAssertEqual(appState.workstreams(named: "login").map(\.place), ["Furina · W1"])
        XCTAssertEqual(appState.workstreams(named: "login").first?.status, "Working · step 2 of 2")
        XCTAssertEqual(appState.workstreams(named: ""), [])
    }

    /// The Chats list works a search's rows out as it draws, so work that
    /// moves on while it's searched has it draw again. With no search on, a
    /// bot's every step redraws nothing.
    @MainActor
    func testAChatsSearchHearsItsWorkstreamsMoveOn() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.activeProfile = "furina"
        func work(_ status: String) throws -> BotWorkSnapshot {
            try XCTUnwrap(BotWorkSnapshot(response: [
                "ok": true, "policy": "strict", "bot": "Furina", "bot_chat": "botchat",
                "work": [barRow("W1", status, ["title": "Login bug"])],
            ], profile: "furina"))
        }
        appState.followSearchedWork(true)
        XCTAssertTrue(appState.searchedWorkFollowed.isEmpty, "read once it's connected")
        appState.isConnected = true
        appState.botWork.set(try work("starting"))
        var draws = 0
        let watch = appState.objectWillChange.sink { draws += 1 }
        defer { watch.cancel() }
        appState.botWork.set(try work("running"))
        XCTAssertEqual(draws, 0, "nothing searches")
        appState.followSearchedWork(true)
        appState.botWork.set(try work("done"))
        XCTAssertEqual(draws, 1)
        XCTAssertEqual(appState.workstreams(named: "login").first?.status, "Done")
        appState.botWork.set(try work("done"))
        XCTAssertEqual(draws, 1, "it says the same")
        appState.followSearchedWork(false)
        appState.botWork.set(try work("running"))
        XCTAssertEqual(draws, 1)
    }

    /// The Work list closes only over the chat it was opened on, and a
    /// search marks only that one: another bot, or another dashboard, can
    /// hold a chat of the same id.
    @MainActor
    func testAWorkstreamOnScreenIsItsOwnBots() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        XCTAssertFalse(appState.isOnScreen(workstream: "20261101_w1", profile: "furina", in: nil))
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        appState.activeProfile = "furina"
        appState.activeSessionId = "20261101_w1"
        XCTAssertTrue(appState.isOnScreen(workstream: "20261101_w1", profile: "Furina", in: nil))
        XCTAssertFalse(appState.isOnScreen(workstream: "20261101_w2", profile: "furina", in: nil))
        XCTAssertFalse(appState.isOnScreen(workstream: "20261101_w1", profile: "atlas", in: nil))
        XCTAssertFalse(appState.isOnScreen(workstream: "20261101_w1", profile: "furina", in: UUID()))
        // One put away before this list was read, known only by its chat.
        appState.activeSessionId = "20261101_old"
        XCTAssertTrue(appState.isOnScreen(workstream: "20261101_old", profile: "furina", in: nil))
        XCTAssertFalse(appState.isOnScreen(workstream: "20261101_old", profile: "atlas", in: nil))
    }

    /// Under a workstream's title: the step its checklist is on while it
    /// works, else where it stands.
    func testAWorkstreamsTitleSaysTheStepItIsOn() throws {
        let items = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")).items
        XCTAssertEqual(items[0].titleStatus, "Working · step 2 of 2")
        XCTAssertEqual(items[1].titleStatus, "Interrupted")
        let noList = try XCTUnwrap(BotWorkItem(row: barRow("W5", "running")))
        XCTAssertEqual(noList.titleStatus, "Working")
    }

    /// A Stop moves the strip's counts at once, before the next read.
    func testAReplacedRowMovesTheCounts() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        let stopped = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "status": "stopped",
                                                      "session_id": "20261101_w1", "actions": ["continue", "send"]]))
        let after = snapshot.replacing(stopped)
        XCTAssertEqual(after.workingCount, 0)
        XCTAssertEqual(after.needsYouCount, 1)
        XCTAssertEqual(after.items.first?.status, "stopped")
        XCTAssertEqual(snapshot.replacing(try XCTUnwrap(BotWorkItem(row: ["ref": "W9", "kind": "workstream"]))), snapshot)
    }

    /// The bot's list as a plugin that tells work from waits sends it: W1
    /// works, W2 waits on its own job.
    private func countedResponse(limit: Int = 12, held: Int = 2, free: Int = 10, waiting: Int = 1, unclear: Int = 0) -> [String: Any] {
        var response = workResponse()
        response["counts"] = ["working": 2, "at_work": 1, "needs_you": 0, "ready": 0]
        response["capacity"] = ["limit": limit, "held": held, "free": free, "working": 1, "waiting": waiting, "needs_you": 0, "unclear": unclear]
        response["work"] = [barRow("W1", "running"), barRow("W2", "running", ["assignment_state": "waiting"])]
        return response
    }

    /// A workstream that only waits on its own job never reads as working,
    /// and what's free is the number the plugin starts one by (Eric,
    /// 2026-12-26: "I very much depend on seeing how many workstreams are
    /// actually working").
    func testWaitsAreNotWorkAndTheFreePlacesAreThePluginsOwn() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina"))
        XCTAssertEqual([snapshot.workingCount, snapshot.waitingCount], [1, 1])
        XCTAssertEqual(snapshot.freeText, "10 free")
        XCTAssertEqual(snapshot.stripText, "1 working · 1 waiting · 10 free")
        XCTAssertTrue(snapshot.goesOn)
        let full = try XCTUnwrap(BotWorkSnapshot(response: countedResponse(held: 14, free: 0, unclear: 1), profile: "furina"))
        XCTAssertEqual(full.freeText, "0 free · 1 unclear")
        // An earlier read, or workstreams off, promises nothing.
        var kept = snapshot
        kept.isKept = true
        XCTAssertNil(kept.freeText)
        var off = countedResponse()
        off["policy"] = "off"
        XCTAssertNil(try XCTUnwrap(BotWorkSnapshot(response: off, profile: "furina")).freeText)
    }

    /// A count that's missing or doesn't add up shows no free number, and
    /// an older plugin's strip stays as it was.
    func testNoPlaceIsCalledFreeOnAGuess() throws {
        let old = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertNil(old.freeText)
        XCTAssertFalse(old.tellsWaits)
        XCTAssertEqual(old.stripText, "1 working · 1 needs you")
        for wrong in [countedResponse(free: 11), countedResponse(held: -1, free: 13), countedResponse(waiting: 3),
                      countedResponse(held: .max, free: 0, waiting: .max, unclear: 1)] {
            let snapshot = try XCTUnwrap(BotWorkSnapshot(response: wrong, profile: "furina"))
            XCTAssertNil(snapshot.capacity)
            XCTAssertNil(snapshot.freeText)
            XCTAssertEqual(snapshot.workingCount, 1)
            XCTAssertEqual(snapshot.waitingCount, 1, "a wait is still one, and never more than hold a place")
        }
        // Whole numbers only: neither a yes nor a half is a count.
        for odd in [true, 1.5, "1"] as [Any] {
            var response = countedResponse()
            var row = response["capacity"] as? [String: Any] ?? [:]
            row["waiting"] = odd
            response["capacity"] = row
            let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
            XCTAssertNil(snapshot.freeText)
            XCTAssertEqual(snapshot.waitingCount, 1, "read off its rows")
        }
        var part = countedResponse()
        part["capacity"] = ["limit": 12, "held": 2]
        let partly = try XCTUnwrap(BotWorkSnapshot(response: part, profile: "furina"))
        XCTAssertNil(partly.freeText)
        XCTAssertEqual(partly.waitingCount, 1, "read off its rows")
    }

    /// The counts follow the user's own tap before the next read: one that
    /// waited leaves the waits, never the work, and one started again hides
    /// the free number until the plugin has counted it.
    func testATapMovesWaitsAndWorkApart() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina"))
        let stopped = snapshot.replacing(try XCTUnwrap(BotWorkItem(row: barRow("W2", "stopped"))))
        XCTAssertEqual([stopped.workingCount, stopped.waitingCount], [1, 0])
        let again = stopped.replacing(try XCTUnwrap(BotWorkItem(row: barRow("W2", "running"))))
        XCTAssertEqual([again.workingCount, again.waitingCount], [2, 0])
    }

    /// The free number goes with a tap that may change it, whatever comes
    /// of the tap, and with a read that failed; the next answer has it back.
    @MainActor
    func testTheFreeNumberLastsOnlyAsLongAsItsRead() throws {
        let store = BotWorkStore()
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina"))
        for change in [store.noteAction, store.noteUnread] {
            store.set(snapshot)
            XCTAssertEqual(store.snapshot("furina")?.freeText, "10 free")
            change("furina")
            XCTAssertNil(store.snapshot("furina")?.freeText)
            XCTAssertEqual(store.snapshot("furina")?.waitingCount, 1)
        }
        store.set(snapshot)
        XCTAssertEqual(store.snapshot("furina")?.stripText, "1 working · 1 waiting · 10 free")
    }

    /// A yes, a part of one or a number no bot could have is no count, and
    /// none of them ends the app as a tap adds one to it (#5468).
    func testABrokenCountIsNoCount() throws {
        func read(_ key: String, _ value: Any) throws -> BotWorkSnapshot {
            var response = countedResponse()
            var counts = response["counts"] as? [String: Any] ?? [:]
            counts["questions"] = 1
            counts[key] = value
            response["counts"] = counts
            return try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        }
        let started = try XCTUnwrap(BotWorkItem(row: barRow("W3", "running")))
        for odd in [true, 1.5, "1", -1, Int.max] as [Any] {
            let atWork = try read("at_work", odd)
            XCTAssertFalse(atWork.tellsWaits, "\(odd)")
            XCTAssertEqual([atWork.workingCount, atWork.waitingCount], [2, 0], "read as an older plugin's")
            XCTAssertEqual(atWork.reopening(started).workingCount, 3)
            for key in ["working", "needs_you", "ready", "background"] {
                let snapshot = try read(key, odd)
                XCTAssertEqual([snapshot.workingCount, snapshot.needsYouCount, snapshot.readyCount, snapshot.backgroundCount], [1, 1, 0, 0], "\(key): \(odd)")
            }
            var older = workResponse()
            older["counts"] = ["working": odd]
            older["resolved_count"] = odd
            let old = try XCTUnwrap(BotWorkSnapshot(response: older, profile: "furina"))
            XCTAssertEqual([old.workingCount, old.resolvedCount], [0, 0])
            XCTAssertEqual(old.reopening(started).workingCount, 1)
        }
        for odd in [true, 1.5, "1", -1, Int.max] as [Any] {
            let asked = try read("questions", odd)
            XCTAssertEqual([asked.questionCount, asked.needsYouCount], [0, 0], "\(odd)")
            var response = countedResponse()
            response["bot_chat_agents"] = odd
            XCTAssertEqual(BotWorkSnapshot(response: response, profile: "furina")?.botChatAgentCount, 0, "\(odd)")
        }
        XCTAssertEqual(try read("at_work", 7).workingCount, 7)
    }

    /// Work the plugin can't read isn't listed, so the line under the title
    /// still leads to where it's named.
    func testUnreadableWorkAloneStillShows() throws {
        var response = countedResponse(held: 1, free: 11, waiting: 0, unclear: 1)
        response["work"] = [] as [[String: Any]]
        response["counts"] = ["working": 0, "at_work": 0, "needs_you": 0, "ready": 0]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(snapshot.freeText, "11 free · 1 unclear")
        XCTAssertNotNil(snapshot.stripText)
        // A saved list names none, so its line would lead to "No work yet".
        var kept = snapshot
        kept.isKept = true
        XCTAssertNil(kept.stripText)
    }

    /// On Bots Home a bot whose workstreams only wait is still, with no
    /// orb; anything it does itself comes first.
    func testABotWhoseWorkOnlyWaitsIsNotAtWork() throws {
        var response = countedResponse()
        response["counts"] = ["working": 1, "at_work": 0, "needs_you": 0, "ready": 0]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let status = BotPortraitStatus.of(snapshot)
        XCTAssertEqual(status, .waiting(1))
        XCTAssertEqual(status.title, "1 waiting")
        XCTAssertNil(status.orb)
        XCTAssertEqual(status.symbol, "hourglass")
        XCTAssertEqual(status.tint, .secondary)
        XCTAssertEqual(PetPose(status), .waiting)
        XCTAssertEqual(BotPortraitStatus.of(snapshot, chats: BotLiveChats(working: 1, waiting: 0)), .replying(nil))
        XCTAssertEqual(BotPortraitStatus.of(snapshot, chats: BotLiveChats(working: 0, waiting: 1)), .needsYou(1))
        XCTAssertEqual(BotPortraitStatus.of(try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina"))), .working(1))
    }

    /// Issue 2142: a workstream whose turn ended while delegate agents it
    /// started still run stays Working, and its card says what it waits for.
    func testAWorkstreamWaitingForItsAgentsSaysSo() throws {
        let waiting = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W1", "kind": "workstream", "status": "running", "agents": 2,
            "checklist": [["step": "Find the cause", "state": "doing"]],
        ]))
        XCTAssertEqual(waiting.awaitedAgentCount, 2)
        XCTAssertTrue(waiting.isWorking)
        XCTAssertEqual(waiting.doing, AppLocalization.string("Waiting for \(2) background agents"))
        let working = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W2", "kind": "workstream", "status": "running",
            "checklist": [["step": "Find the cause", "state": "doing"]],
        ]))
        XCTAssertEqual(working.awaitedAgentCount, 0, "an older plugin names none")
        XCTAssertEqual(working.doing, "Find the cause")
        let done = try XCTUnwrap(BotWorkItem(row: ["ref": "W3", "kind": "workstream", "status": "done", "agents": 1]))
        XCTAssertNil(done.doing)
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "A1", "kind": "ask_out", "agents": 3])).awaitedAgentCount, 0)
    }

    /// Issue 2788: a workstream the bot started on a model the user's words
    /// named carries it for its card; one on the Workstream Model has none.
    func testAWorkstreamCarriesTheModelTheBotNamedForIt() throws {
        let named = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W1", "kind": "workstream", "status": "running",
            "model": ["model": "claude-opus-5-5", "provider": "anthropic", "reasoning_effort": "xhigh"],
        ]))
        XCTAssertEqual(named.model, BotWorkSettings.Model(model: "claude-opus-5-5", provider: "anthropic",
                                                          reasoningEffort: "xhigh"))
        XCTAssertNil(try XCTUnwrap(BotWorkItem(row: ["ref": "W2", "kind": "workstream", "model": NSNull()])).model)
        XCTAssertNil(try XCTUnwrap(BotWorkItem(row: ["ref": "W3", "kind": "workstream"])).model,
                     "an older plugin names none")
        XCTAssertNil(try XCTUnwrap(BotWorkItem(row: ["ref": "W4", "kind": "workstream",
                                                     "model": ["reasoning_effort": "high"]])).model,
                     "a level alone names no model of the bot's")
        XCTAssertNil(try XCTUnwrap(BotWorkItem(row: ["ref": "A1", "kind": "ask_out",
                                                     "model": ["model": "gpt-5.5"]])).model)
    }

    /// Design D (Eric 2026-11-20): each status its own color on the work
    /// card's mark and chip, and the Bots Home pill's working in blue too.
    func testAWorkCardsStatusHasItsOwnColor() throws {
        func item(_ status: String) throws -> BotWorkItem {
            try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "status": status]))
        }
        XCTAssertEqual(BotWorkLook.tint(try item("running")), .blue)
        XCTAssertEqual(BotWorkLook.tint(try item("starting")), .blue)
        XCTAssertEqual(BotWorkLook.tint(try item("ready")), .green)
        XCTAssertEqual(BotWorkLook.tint(try item("failed")), .red)
        XCTAssertEqual(BotWorkLook.tint(try item("needs_you")), .orange)
        XCTAssertEqual(BotWorkLook.tint(try item("done")), .secondary)
        XCTAssertEqual(BotWorkLook.tint(try item("waiting")), .blue)
        XCTAssertEqual(BotWorkLook.tint(try item("interrupted")), .orange)
        XCTAssertEqual(BotWorkLook.tint(try item("stopped")), .secondary)
        XCTAssertEqual(BotPortraitStatus.working(2).tint, .blue)
    }

    /// A workstream's worktree branch, for the user to merge.
    func testAWorkstreamsWorktreeBranchIsShown() throws {
        let branched = try XCTUnwrap(BotWorkItem(row: ["ref": "W3", "kind": "workstream", "status": "done",
                                                        "branch": " hermes-subagent/subagent-work-default-w3-ab12 "]))
        XCTAssertEqual(branched.branch, "hermes-subagent/subagent-work-default-w3-ab12")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "W4", "kind": "workstream"])).branch, "")
    }

    /// Work started from a group room names the room it reports back into;
    /// an ask never does.
    func testWorkStartedFromAGroupRoomNamesTheRoom() throws {
        let fromRoom = try XCTUnwrap(BotWorkItem(row: ["ref": "W9", "kind": "workstream", "status": "running",
                                                        "room": " room-1 "]))
        XCTAssertEqual(fromRoom.room, "room-1")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "W10", "kind": "workstream"])).room, "")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "A1", "kind": "ask_out", "room": "room-1"])).room, "")
    }

    /// An ask to a bot on the user's other Hermes (notifier issue 1617) names
    /// that Hermes, and reads "Not delivered" until its receipt comes; an ask
    /// here, or one from there, is always delivered.
    func testAnAskToTheOtherHermesSaysWhenItHasntArrived() throws {
        let sending = try XCTUnwrap(BotWorkItem(row: ["ref": "A2", "kind": "ask_out", "status": "waiting",
                                                       "bot": "Kazuha on Linux", "far": "Linux", "delivered": false]))
        XCTAssertEqual(sending.farHermes, "Linux")
        XCTAssertFalse(sending.isDelivered)
        XCTAssertEqual(sending.statusText, AppLocalization.string("Not delivered to \("Kazuha on Linux") yet",
                                                                  table: .bots))
        let delivered = try XCTUnwrap(BotWorkItem(row: ["ref": "A2", "kind": "ask_out", "status": "waiting",
                                                         "bot": "Kazuha on Linux", "far": "Linux", "delivered": true]))
        XCTAssertEqual(delivered.statusText, AppLocalization.string("Waiting on \("Kazuha on Linux")", table: .bots))
        XCTAssertTrue(try XCTUnwrap(BotWorkItem(row: ["ref": "A1", "kind": "ask_out", "status": "waiting",
                                                       "bot": "Nahida"])).isDelivered)
        let fromThere = try XCTUnwrap(BotWorkItem(row: ["ref": "A3", "kind": "ask_in", "status": "running",
                                                         "bot": "Furina on Windows", "far": "Windows",
                                                         "delivered": false]))
        XCTAssertTrue(fromThere.isDelivered)
        XCTAssertEqual(fromThere.farHermes, "Windows")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "far": "Linux"])).farHermes, "")
    }

    /// A voice call's job is marked as the call's; anything else is the bot's own.
    func testACallsJobIsMarkedAsTheCalls() throws {
        let job = try XCTUnwrap(BotWorkItem(row: ["ref": "W5", "kind": "workstream", "status": "running",
                                                   "from_call": "watch"]))
        XCTAssertEqual(job.fromCall, "watch")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "W6", "kind": "workstream", "from_call": "car"])).fromCall, "")
        XCTAssertEqual(try XCTUnwrap(BotWorkItem(row: ["ref": "W7", "kind": "workstream"])).fromCall, "")
        // A Bot Chat call's own workstream: the app row's `call` (the tool row's `started_in_call`).
        let own = try XCTUnwrap(BotWorkItem(row: ["ref": "W8", "kind": "workstream", "status": "running", "call": "phone"]))
        XCTAssertEqual(own.startedInCall, "phone")
        XCTAssertEqual(own.fromCall, "")
        // Its chat stays a Voice Jobs chat, not a workstream's.
        var response = workResponse()
        var rows = response["work"] as? [[String: Any]] ?? []
        rows[0]["from_call"] = "phone"
        response["work"] = rows
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let session = try XCTUnwrap(rows[0]["session_id"] as? String)
        XCTAssertNil(snapshot.item(forSession: [session]))
        // And it stays in the Chats list and search.
        XCTAssertFalse(snapshot.sessionIDs.contains(session))
    }

    /// A dropped adopt goes once more, and not after a switch to another dashboard.
    @MainActor
    func testADroppedAdoptIsSentOnceMoreOnItsOwnDashboard() async {
        struct Dropped: Error {}
        var failures = 0
        var sent = await AppState.adoptOnce(stillCurrent: { true }, send: { throw Dropped() }, wait: {},
                                            failed: { _, _ in failures += 1 })
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(failures, 2)
        sent = await AppState.adoptOnce(stillCurrent: { true }, send: {}, wait: {}, failed: { _, _ in })
        XCTAssertEqual(sent, 1)
        var current = true
        sent = await AppState.adoptOnce(stillCurrent: { current }, send: { throw Dropped() },
                                        wait: { current = false }, failed: { _, _ in })
        XCTAssertEqual(sent, 1, "switched dashboards before the retry")
        let here = UUID()
        XCTAssertTrue(AppState.sameDashboard(madeOn: here, now: here, appAlive: true))
        XCTAssertFalse(AppState.sameDashboard(madeOn: here, now: UUID(), appAlive: true), "another dashboard")
        XCTAssertFalse(AppState.sameDashboard(madeOn: here, now: nil, appAlive: true), "no dashboard")
        XCTAssertFalse(AppState.sameDashboard(madeOn: here, now: here, appAlive: false), "the app is gone")
    }

    /// A call's job is sent to its bot's registry only where the plugin keeps bot work.
    func testACallsJobIsKeptOnlyWhereThePluginKeepsBotWork() {
        let keeps = NotifierPluginStatus(state: .reported(version: "0.130.0", capabilities: [BotWorkstreamsClient.adoptCapability]))
        let older = NotifierPluginStatus(state: .reported(version: "0.120.0", capabilities: ["work"]))
        XCTAssertEqual(AppState.voiceJobAdoptVia(plugin: keeps, sessionID: "s1", fromWatch: false), "phone")
        XCTAssertEqual(AppState.voiceJobAdoptVia(plugin: keeps, sessionID: "s1", fromWatch: true), "watch")
        XCTAssertNil(AppState.voiceJobAdoptVia(plugin: keeps, sessionID: "", fromWatch: false))
        XCTAssertNil(AppState.voiceJobAdoptVia(plugin: older, sessionID: "s1", fromWatch: false))
        XCTAssertNil(AppState.voiceJobAdoptVia(plugin: NotifierPluginStatus(state: .unknown), sessionID: "s1", fromWatch: false))
    }

    /// Pin, Resolve and Reopen: what the plugin offers, and the list as
    /// each leaves it before the next read.
    func testFilingWorkMovesItBetweenTheLists() throws {
        var response = workResponse()
        response["resolved_count"] = 4
        response["workstream_sessions"] = ["20261101_w1", "20261031_old"]
        var rows = response["work"] as? [[String: Any]] ?? []
        rows[0]["pinned"] = true
        rows[0]["manage"] = ["unpin"]
        response["work"] = rows
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(snapshot.pinned.map(\.ref), ["W1"])
        XCTAssertEqual(snapshot.active.map(\.ref), ["W2", "A1"])
        XCTAssertEqual(snapshot.items[0].manage, [.unpin])
        XCTAssertEqual(snapshot.resolvedCount, 4)
        // A resolved workstream's chat stays out of the chat lists.
        XCTAssertTrue(snapshot.sessionIDs.contains("20261031_old"))

        let resolved = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W2", "kind": "workstream", "status": "interrupted", "closed": true,
            "closed_at": 1_800_000_100.0, "resolved_by": "user", "manage": ["reopen"],
        ]))
        let after = snapshot.replacing(resolved)
        XCTAssertFalse(after.items.contains { $0.ref == "W2" })
        XCTAssertEqual(after.needsYouCount, 0)
        XCTAssertEqual(after.resolvedCount, 5)
        XCTAssertEqual(resolved.resolvedBy, "user")
        XCTAssertEqual(resolved.closedAt, Date(timeIntervalSince1970: 1_800_000_100))
        // Resolved before it finished: it reads as resolved, not as needing you.
        XCTAssertTrue(resolved.isResolvedUnfinished)
        XCTAssertEqual(resolved.statusText, AppLocalization.string("Resolved"))

        let reopened = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W2", "kind": "workstream", "status": "interrupted", "session_id": "20261101_w2",
            "manage": ["pin", "resolve"], "actions": ["continue", "stop", "send"],
        ]))
        let back = after.reopening(reopened)
        XCTAssertEqual(back.items.first?.ref, "W2")
        XCTAssertEqual(back.needsYouCount, 1)
        XCTAssertEqual(back.resolvedCount, 4)
    }

    /// Mark as resolved is on the card of work that's at rest or only says
    /// it needs the user, never on work still going; resolved work has Reopen.
    func testACardOffersOneFiling() throws {
        func row(_ status: String, _ manage: [String], closed: Bool = false) throws -> BotWorkItem {
            try XCTUnwrap(BotWorkItem(row: [
                "ref": "W2", "kind": "workstream", "status": status, "session_id": "20261101_w2", "manage": manage,
                "closed": closed, "checklist": [["step": "Ask which region", "state": "doing"]],
            ]))
        }
        XCTAssertEqual(try row("needs_you", ["pin", "resolve", "leave_alone"]).filing, .resolve)
        XCTAssertEqual(try row("done", ["unpin", "resolve"]).filing, .resolve)
        XCTAssertNil(try row("running", ["pin", "leave_alone"]).filing)
        XCTAssertNil(try row("stopped", [], closed: true).filing)
        // Put away while it needed the user: Reopen, with nothing said to be going on.
        let away = try row("needs_you", ["reopen"], closed: true)
        XCTAssertEqual(away.filing, .reopen)
        XCTAssertNil(away.doing)
        XCTAssertFalse(away.needsYou)
        XCTAssertEqual(away.statusText, AppLocalization.string("Resolved"))
        XCTAssertEqual(try row("needs_you", ["resolve"]).doing, "Ask which region")
    }

    /// Marking a stale "Needs you" as resolved is one request to the plugin:
    /// the row moves to Resolved and the Needs you list is read again. One
    /// the plugin refuses stays, with its words.
    @MainActor
    func testMarkAsResolvedPutsAStaleNeedsYouAway() async throws {
        let suite = "BotWorkstreamsResolveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.isConnected = true
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.327.0", capabilities: [NeedsYouStore.capability, DashboardPath.dashboardProfilesCapability]
        ))
        var response = workResponse()
        var rows = try XCTUnwrap(response["work"] as? [[String: Any]])
        rows[1]["status"] = "needs_you"
        rows[1]["manage"] = ["pin", "resolve"]
        response["work"] = rows
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        appState.botWork.set(snapshot)
        let item = try XCTUnwrap(snapshot.items.first { $0.ref == "W2" })
        XCTAssertTrue(item.needsYou)

        let refused = Task { await appState.actOnWorkstream(item, profile: "furina", action: .resolve) }
        try await held.waitForRequests(1, method: "POST")
        try await held.answer(["detail": "W2 is waiting for your answer right now.", "code": "still_running"],
                              status: 409, toMethod: "POST")
        let wasRefused = await refused.value
        XCTAssertFalse(wasRefused)
        XCTAssertEqual(appState.botWork.refusal("furina"), "W2 is waiting for your answer right now.")
        XCTAssertTrue(appState.botWork.snapshot("furina")?.items.contains { $0.ref == "W2" } == true)
        XCTAssertFalse(held.sent.contains { $0.path == NeedsYouStore.path }, "nothing changed for Needs you")

        let resolved = Task { await appState.actOnWorkstream(item, profile: "furina", action: .resolve) }
        try await held.waitForRequests(2, method: "POST")
        let sent = try XCTUnwrap(held.requests(method: "POST").last)
        XCTAssertEqual(sent.path, "\(BotWorkstreamsClient.path)/W2/resolve")
        var closed = rows[1]
        closed["closed"] = true
        closed["closed_at"] = 1_800_000_100.0
        closed["resolved_by"] = "user"
        closed["manage"] = ["reopen"]
        try await held.answer(["ok": true, "ref": "W2", "work": closed], toMethod: "POST")
        let done = await resolved.value
        XCTAssertTrue(done)
        XCTAssertFalse(appState.botWork.snapshot("furina")?.items.contains { $0.ref == "W2" } == true)
        XCTAssertEqual(appState.botWork.resolvedList("furina")?.items.first?.ref, "W2")
        XCTAssertEqual(held.requests(method: "POST").count, 2, "no stop, answer or approval goes with it")
        for _ in 0..<500 where !held.sent.contains(where: { $0.path == NeedsYouStore.path }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(held.sent.contains { $0.path == NeedsYouStore.path }, "Needs you is read again")
    }

    /// A pin moves a row to Pinned; with only resolved work left the bar
    /// still shows, for All; a reopen leaves the Resolved list.
    @MainActor
    func testPinnedAndResolvedWorkStayReachable() throws {
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        let pinned = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W2", "kind": "workstream", "status": "interrupted", "pinned": true,
            "session_id": "20261101_w2", "manage": ["unpin", "resolve"],
        ]))
        let after = snapshot.replacing(pinned)
        XCTAssertEqual(after.pinned.map(\.ref), ["W2"])
        XCTAssertFalse(after.active.contains { $0.ref == "W2" })

        let onlyResolved = try XCTUnwrap(BotWorkSnapshot(
            response: ["ok": true, "policy": "strict", "work": [], "resolved_count": 2], profile: "furina"))
        XCTAssertNotNil(onlyResolved.stripText)

        let store = BotWorkStore()
        let resolved = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W3", "kind": "workstream", "status": "done", "closed": true, "closed_at": 1_800_000_000.0,
            "resolved_by": "bot", "session_id": "20261101_w3", "manage": ["reopen"],
        ]))
        XCTAssertFalse(resolved.needsYou)
        store.setResolvedList(BotWorkStore.ResolvedList(items: [resolved]), profile: "furina")
        XCTAssertEqual(store.workstream(forSession: ["20261101_w3"])?.item.ref, "W3")
        let reopened = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W3", "kind": "workstream", "status": "done", "session_id": "20261101_w3", "manage": ["pin", "resolve"],
        ]))
        store.fileResolved(reopened, profile: "furina")
        XCTAssertEqual(store.resolvedList("furina")?.items, [])
        // Resolved with no Resolved list read yet: its chat still knows it.
        let fresh = BotWorkStore()
        fresh.fileResolved(resolved, profile: "furina")
        XCTAssertEqual(fresh.workstream(forSession: ["20261101_w3"])?.item.ref, "W3")
        XCTAssertEqual(fresh.resolvedList("furina")?.more, true)  // the rest pages in after it
    }

    /// The card ends where the runtime text begins, however the plugin words it, and shows what the user asked in another chat.
    func testABriefEndsWhereTheRuntimeTextBegins() throws {
        for after in ["a turn ending is not completion.", "never spend a step on work_progress alone."] {
            let raw = "You're working on a task for Herta, who coordinates the user's work in their Bot Chat."
                + "\n\nThe user's message that asked for this, as they wrote it in W1's chat (this is the user speaking; the rest is Herta's):\n«Redo Settings too»"
                + "\n\nOriginal assignment (later direction may amend it):\nInspect the build.\n\nAssignment runtime: " + after
            let brief = try XCTUnwrap(WorkstreamBrief.parse(raw))
            XCTAssertEqual(brief.task, "Inspect the build.")
            XCTAssertEqual(brief.userWords, "Redo Settings too")
        }
    }

    @MainActor
    func testManagedCoordinatorRowsSurviveHistoryAndCache() throws {
        let start = "You're working on a task for Herta, who coordinates the user's work in their Bot Chat."
            + "\n" + String(repeating: "private instructions ", count: 430)
            + "\n\nThe user's message that Herta is answering:\n«A quoted example:\n\nTask:\nold»"
            + "\n\nOriginal assignment (later direction may amend it):\nInspect the build."
            + "\nDirection order: current user instructions supersede history.\n\nAssignment runtime: a turn ending is not completion."
        let update = "Herta, who coordinates this work, passes on:\nContinue the build."
        let facts: [[String: Any]] = [["row_id": 1, "kind": "start", "bytes": start.utf8.count],
                                      ["row_id": 2, "kind": "send", "bytes": update.utf8.count]]
        let work = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "session_id": "s", "coordinator_rows": facts]))
        let raw: [[String: Any]] = [["role": "user", "row_id": 1, "content": start],
                                    ["role": "user", "id": 2, "content": update, "display_kind": "steer"],
                                    ["role": "user", "id": 3, "content": update]]
        let messages = MessageNormalizer.normalizeMessages(raw.map(AnyCodable.from))
        XCTAssertEqual(messages.count, 3)
        for message in messages {
            let cached = try XCTUnwrap(OfflineCachedMessage(message))
            let reopened = try JSONDecoder().decode(OfflineCachedMessage.self, from: JSONEncoder().encode(cached)).chatMessage
            for row in [message, reopened] {
                XCTAssertNil(WorkstreamBrief.attributed(row, rows: [:]))
                let card = WorkstreamBrief.attributed(row, rows: work.coordinatorRows)
                if row.rowId == 1 {
                    XCTAssertEqual(card?.task, "Inspect the build.")
                    XCTAssertEqual(card?.bot, "Herta")
                    XCTAssertEqual(row.content, start)
                } else if row.rowId == 2 {
                    XCTAssertTrue(row.isSteer)
                    XCTAssertEqual(card?.isFollowUp, true)
                    XCTAssertEqual(card?.task, "Continue the build.")
                } else {
                    XCTAssertNil(card)
                    XCTAssertEqual(row.content, update)
                }
            }
        }
        // A row named twice proves nothing about who wrote it.
        let repeated = WorkstreamBrief.receipts(facts + facts)
        XCTAssertEqual(Set(repeated.values.map(\.kind)), [""])
        for message in messages { XCTAssertNil(WorkstreamBrief.attributed(message, rows: repeated)) }
    }

    func testAWorkstreamsBriefReadsAsItsTask() throws {
        let text = "You're working on a task for Hermes, who coordinates the user's work in their Bot Chat. "
            + "This chat is that workstream (W45: Disk).\n\nThe user's message that Hermes is answering now, as "
            + "they wrote it (this is the user speaking; Hermes's own words are Hermes's):\n«Check how much disk "
            + "is free»\n\nTask:\nRun `df -h /` and return the Avail value.\nBefore a step that can't be undone "
            + "(deleting, sending), only the user's own words count."
        let brief = try XCTUnwrap(WorkstreamBrief.parse(text))
        XCTAssertEqual(brief.bot, "Hermes")
        XCTAssertEqual(brief.task, "Run `df -h /` and return the Avail value.")
        XCTAssertEqual(brief.userWords, "Check how much disk is free")
        // A "Task:" line in the user's own words stays theirs.
        let pasted = try XCTUnwrap(WorkstreamBrief.parse(
            text.replacingOccurrences(of: "«Check how much disk is free»", with: "«Notes:\n\nTask:\ncheck disk»")
        ))
        XCTAssertEqual(pasted.task, "Run `df -h /` and return the Avail value.")
        XCTAssertEqual(pasted.userWords, "Notes:\n\nTask:\ncheck disk")
        // A brief quoting no words keeps a quote-shaped example in its task.
        let example = "You're working on a task for Hermes, who coordinates the user's work in their Bot Chat."
            + "\n\nTask:\nExplain this example:\n\nThe user's message that Hermes is answering:\n«hello»\n\nTask:\nexample"
        let plain = try XCTUnwrap(WorkstreamBrief.parse(example))
        XCTAssertTrue(plain.task.hasPrefix("Explain this example:"))
        XCTAssertTrue(plain.task.hasSuffix("example"))
        XCTAssertNil(plain.userWords)
        XCTAssertNil(WorkstreamBrief.parse("Run df -h / please.\n\nTask:\nNothing"))
        XCTAssertNil(WorkstreamBrief.parse("You're working on a task for Hermes, who coordinates it."))
    }

    func testWhatTheCoordinatorPassesOnReadsAsItsNote() throws {
        // Zhongli's hand-off follow-up, 2026-12-06: the brief held only
        // "you can quit it", so the coordinator sent the task.
        let words = "Zhongli, who coordinates this work, passes on:\nTask: disable Chrome's on-device AI model.\n"
            + "Step 1: read https://chromeenterprise.google/policies/gen-ai-local-foundational-model-settings/ first."
        let quote = "\n\nThe user's message that Zhongli is answering now, as they wrote it (this is the user "
            + "speaking; Zhongli's own words are Zhongli's):\n«you can quit it»"
        let plain = try XCTUnwrap(WorkstreamBrief.parseFollowUp(words))
        XCTAssertEqual(plain.bot, "Zhongli")
        XCTAssertTrue(plain.isFollowUp)
        XCTAssertTrue(plain.task.hasPrefix("Task: disable Chrome"))
        XCTAssertTrue(plain.task.hasSuffix("first."))
        XCTAssertNil(plain.userWords)
        let quoting = try XCTUnwrap(WorkstreamBrief.parseFollowUp(words + quote))
        XCTAssertEqual(quoting.userWords, "you can quit it")
        XCTAssertTrue(quoting.task.hasSuffix("first."))
        // A quote with the coordinator's own words after it stays theirs.
        XCTAssertNil(try XCTUnwrap(WorkstreamBrief.parseFollowUp(words + quote + "\nThen tell me.")).userWords)
        XCTAssertNil(WorkstreamBrief.parseFollowUp("Zhongli, who coordinates this work, passes on:\n  "))
        XCTAssertNil(WorkstreamBrief.parseFollowUp("Zhongli, who coordinates this work, passes on: inline"))
        XCTAssertNil(WorkstreamBrief.parse(words))
        XCTAssertFalse(try XCTUnwrap(WorkstreamBrief.parse("You're working on a task for Hermes, who coordinates "
            + "the user's work.\n\nTask:\nRun it")).isFollowUp)
    }

    @MainActor
    func testWorkStoreFindsTheWorkstreamAChatIs() throws {
        let store = BotWorkStore()
        store.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        XCTAssertEqual(store.workstream(forSession: ["rt-1", "20261101_w1"])?.item.ref, "W1")
        XCTAssertEqual(store.workstream(forSession: ["20261101_w1"])?.profile, "furina")
        XCTAssertNil(store.workstream(forSession: ["other"]))
        XCTAssertTrue(store.workstreamSessionIDs.contains("20261101_w3"))
        store.clear()
        XCTAssertTrue(store.workstreamSessionIDs.isEmpty)
    }

    /// Lists already shown hear when a workstream becomes known, and only then.
    @MainActor
    func testWorkStoreSaysWhenItsWorkstreamsChange() throws {
        let store = BotWorkStore()
        var changes = 0
        store.onWorkstreamsChanged = { changes += 1 }
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        store.set(snapshot)
        XCTAssertEqual(changes, 1)
        store.setRefusal("No.", profile: "furina")
        XCTAssertEqual(changes, 1)
        store.clear()
        XCTAssertEqual(changes, 2)
    }

    /// A workstream that becomes known after All profiles listed it leaves
    /// the list at once, without waiting for All's next read.
    @MainActor
    func testAWorkstreamReadLaterLeavesAllProfiles() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        func row(_ id: String) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: "furina", source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        appState.allProfilesCatalog = AllProfilesCatalog(dashboardID: nil, sessions: [row("20261101_w1"), row("plain")],
                                                         isLoaded: true)
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        XCTAssertEqual(appState.allProfilesCatalog.sessions.map(\.id), ["plain"])
    }

    /// Issue 2768 (#2776's review): a live call from a workstream's chat
    /// talks as the workstream's bot, as Classic and Read Aloud there do,
    /// though its thread names no profile; another chat's call doesn't.
    @MainActor
    func testAWorkstreamChatsCallSpeaksAsItsBot() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        appState.activeSessionId = "20261101_w1"
        let workstream = VoiceThreadTarget(runtimeSessionID: "20261101_w1", storedSessionID: "20261101_w1", title: "Deploy", profile: nil)
        XCTAssertEqual(appState.callSpeaker(for: workstream), "furina")

        appState.activeSessionId = "plain"
        let plain = VoiceThreadTarget(runtimeSessionID: "plain", storedSessionID: "plain", title: "Chat", profile: nil)
        XCTAssertNil(appState.callSpeaker(for: plain))
    }

    /// The list of workstream chats names every workstream ever started, so
    /// the plugin sends it only when it changed since the revision the phone
    /// holds (notifier issue 1732), and the phone puts its own back.
    @MainActor
    func testTheWorkstreamChatsListIsAskedForOnlyWhenItChanged() async throws {
        var asked: [String] = []
        var answers: [[String: Any]] = []
        let client = BotWorkstreamsClient(profile: "furina", parameter: "profile") { path, _, _ in
            asked.append(path)
            return answers.removeFirst()
        }
        var whole = workResponse()
        whole["workstream_sessions"] = ["20261101_w1", "20261031_old"]
        whole["workstream_sessions_rev"] = "abc123"
        answers = [whole]
        let first = try await client.list()
        XCTAssertEqual(asked.last, "/api/plugins/conduit_push/workstreams?profile=furina")
        XCTAssertEqual(first.sessionsRevision, "abc123")

        var lean = workResponse()
        lean["workstream_sessions_rev"] = "abc123"
        answers = [lean]
        let second = try await client.list(holding: first)
        XCTAssertEqual(asked.last, "/api/plugins/conduit_push/workstreams?sessions_rev=abc123&profile=furina")
        XCTAssertEqual(second.knownSessionIDs, ["20261101_w1", "20261031_old"])
        XCTAssertEqual(second.sessionsRevision, "abc123")

        // A changed list comes whole and replaces the one held.
        var changed = workResponse()
        changed["workstream_sessions"] = ["20261101_w1", "20261031_old", "20261102_w3"]
        changed["workstream_sessions_rev"] = "def456"
        answers = [changed]
        let third = try await client.list(holding: second)
        XCTAssertEqual(third.knownSessionIDs.count, 3)
        XCTAssertEqual(third.sessionsRevision, "def456")

        // An answer leaving out a list the phone doesn't hold is never read as no
        // workstreams: the list is asked for again plainly, once.
        answers = [lean, changed]
        let again = try await client.list(holding: third)
        XCTAssertEqual(asked.suffix(2), ["/api/plugins/conduit_push/workstreams?sessions_rev=def456&profile=furina",
                                         "/api/plugins/conduit_push/workstreams?profile=furina"])
        XCTAssertEqual(again.knownSessionIDs.count, 3)
        // Left out on that plain ask too, it's refused, after the two asks alone.
        answers = [lean, lean]
        let before = asked.count
        do {
            _ = try await client.list(holding: third)
            XCTFail("a list left out on the plain ask too was read as empty")
        } catch BotWorkstreamsClient.Failure.unheldSessions {
        } catch {
            XCTFail("refused for another reason: \(error)")
        }
        XCTAssertEqual(Array(asked[before...]), ["/api/plugins/conduit_push/workstreams?sessions_rev=def456&profile=furina",
                                                 "/api/plugins/conduit_push/workstreams?profile=furina"])
        // Left out on a first ask that was plain, or under an empty revision, it's refused.
        var blank = workResponse()
        blank["workstream_sessions_rev"] = ""
        for answer in [lean, blank] {
            answers = [answer]
            do {
                _ = try await client.list()
                XCTFail("a list the phone doesn't hold was read as empty")
            } catch BotWorkstreamsClient.Failure.unheldSessions {
            } catch {
                XCTFail("refused for another reason: \(error)")
            }
        }
        // A plugin before the revision sends the list every time, and the phone asks plainly.
        var older = workResponse()
        older["workstream_sessions"] = ["20261101_w1"]
        answers = [older]
        let plain = try await client.list(holding: BotWorkSnapshot(response: older, profile: "furina"))
        XCTAssertEqual(asked.last, "/api/plugins/conduit_push/workstreams?profile=furina")
        XCTAssertNil(plain.sessionsRevision)
        XCTAssertEqual(plain.knownSessionIDs, ["20261101_w1"])
    }

    /// A resolved workstream is shown in Hermes so Desktop's links open it
    /// (notifier #540), so the Chats list leaves it out by the plugin's
    /// list, including once that list is read after the Chats list was.
    @MainActor
    func testAResolvedWorkstreamStaysOutOfTheChatsList() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        func row(_ id: String) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: nil, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: nil, source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        appState.sessions = [row("20261031_old"), row("plain")]
        XCTAssertEqual(appState.activeProfileSessions.map(\.id), ["20261031_old", "plain"])
        var response = workResponse()
        response["workstream_sessions"] = ["20261101_w1", "20261031_old"]
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")))
        XCTAssertEqual(appState.activeProfileSessions.map(\.id), ["plain"])
    }

    /// A workstream's chat, left out of every list, is never the chat
    /// Conduit opens on by itself, though it's the newest (#1755): Jump to
    /// latest activity, and Continue with nothing saved, pick the newest
    /// listed chat. One the user had open is still resumed by Continue.
    @MainActor
    func testTheChatConduitResumesIsNeverAnUnlistedWorkstream() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatResumeStore(defaults: defaults)
        store.setBehavior(.latestActivity)
        let coordinator = ChatResumeCoordinator(store: store)
        let appState = AppState(defaults: defaults, chatResumeCoordinator: coordinator,
                                loadSavedConnection: false)
        let now = Date().timeIntervalSince1970
        func row(_ id: String, stored: String? = nil, alternates: [String] = [], lineageRoot: String? = nil,
                 at: TimeInterval) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: stored, alternateIds: alternates, title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: at, profile: nil, source: .chat,
                           isActive: false, isArchived: false, lineageRootId: lineageRoot)
        }
        // The resolved workstream was re-keyed: only its stored id is listed.
        let catalog = [row("runtime-w1", stored: "20261101_w1", at: now), row("plain", at: now - 600)]
        func pick() -> String? {
            appState.selectChatResumeTarget(in: catalog, profile: "default", purpose: .automaticReturn,
                                            currentSessionID: nil)?.id
        }
        // Before the bot's work is read nothing names it, so it is the newest.
        XCTAssertEqual(pick(), "runtime-w1")

        var response = workResponse()
        response["workstream_sessions"] = ["20261101_w1"]
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")))
        XCTAssertEqual(pick(), "plain")
        XCTAssertEqual(
            appState.selectChatResumeTarget(in: catalog, profile: "default", purpose: .preserveCurrent,
                                            currentSessionID: nil)?.id,
            "plain"
        )

        coordinator.setBehavior(.continueWhereLeftOff)
        XCTAssertEqual(pick(), "plain")
        coordinator.rememberSession(.dashboard(profile: "default", sessionID: "runtime-w1"), for: "default")
        XCTAssertEqual(pick(), "runtime-w1")

        // A row linked to the workstream only by an alternate id, or only by
        // its lineage root (a compacted workstream's tip), is one too.
        let tips = [row("tip-a", alternates: ["20261101_w1"], at: now + 60),
                    row("tip-b", lineageRoot: "20261101_w1", at: now + 30),
                    row("plain", at: now - 600)]
        XCTAssertEqual(appState.selectChatResumeTarget(in: tips, profile: "default", purpose: .automaticReturn,
                                                       currentSessionID: nil)?.id, "plain")

        // With only workstreams listed there's no chat to pick: a new one starts.
        coordinator.setBehavior(.latestActivity)
        XCTAssertNil(appState.selectChatResumeTarget(in: [catalog[0]], profile: "default",
                                                     purpose: .automaticReturn, currentSessionID: nil))
    }

    /// A refused action clears the last refusal, shows its own at once and
    /// frees its buttons, without waiting for the list to be read again.
    @MainActor
    func testARefusedActionShowsItsRefusalAndFreesItsButtons() async throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        appState.botWork.set(snapshot)
        appState.botWork.setRefusal("An older refusal.", profile: "furina")
        let item = try XCTUnwrap(snapshot.items.first { $0.ref == "W1" })
        // No dashboard yet, so the request fails as one that can't reach the bot.
        let done = await appState.actOnWorkstream(item, profile: "furina", action: .stop)
        XCTAssertFalse(done)
        XCTAssertEqual(appState.botWork.refusal("furina"),
                       AppLocalization.string("Couldn't reach this bot's work. Try again in a moment."))
        XCTAssertFalse(appState.botWork.isActing("W1", profile: "furina"))
    }

    @MainActor
    func testManagedAssignmentIsNotAComposerTurn() async throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults, loadSavedConnection: false)
        app.activeSessionId = "20261101_w1"
        for phase in ["waiting", "working", "recovering", "waiting"] {
            var response = workResponse()
            var rows = try XCTUnwrap(response["work"] as? [[String: Any]])
            rows[0]["assignment_state"] = phase
            response["work"] = rows
            app.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")))
            let item = try XCTUnwrap(app.activeWorkstream?.item)
            XCTAssertTrue(item.actions.contains(.stop) && item.actions.contains(.send))
            XCTAssertEqual(item.statusText, BotWorkItem.statusWord(phase == "working" ? "running" : "waiting"))
            XCTAssertNil(app.workstreamStoppedByComposer)
            // Held up, it isn't drawn at work, on the step it stopped at.
            XCTAssertEqual(item.isWorking, phase == "working")
            XCTAssertEqual(BotWorkLook.drawsOrb(item), phase == "working")
            if phase != "working" {
                XCTAssertEqual(item.titleStatus, BotWorkItem.statusWord("waiting"))
                XCTAssertTrue(item.isActive)
            }
            app.turnState = .idle
            XCTAssertEqual(app.composerAction(hasText: false, hasAttachments: false), .unavailable)
            XCTAssertEqual(app.composerAction(hasText: true, hasAttachments: false), .send)
            app.turnState = .reconnecting
            XCTAssertEqual(app.composerAction(hasText: true, hasAttachments: false), .unavailable)
            app.turnState = .running
            XCTAssertEqual(app.composerAction(hasText: false, hasAttachments: false), .stop)
            XCTAssertEqual(app.composerAction(hasText: true, hasAttachments: true), .queue)
        }
        app.turnState = .idle
        let open = try XCTUnwrap(app.activeWorkstream)
        // The Work button still uses its own route. No real dashboard in this fixture.
        let sent = await app.actOnWorkstream(open.item, profile: open.profile, action: .stop)
        XCTAssertFalse(sent)
        XCTAssertNotNil(app.botWork.refusal(open.profile))
        XCTAssertFalse(app.botWork.isActing(open.item.ref, profile: open.profile))
    }

    /// A running workstream's chat has no bar: the composer's Stop stops it
    /// through the plugin, since its turn isn't on this chat's socket.
    @MainActor
    func testTheComposersStopStopsAnOpenWorkstream() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        appState.activeSessionId = "20261101_w1"
        XCTAssertEqual(appState.workstreamStoppedByComposer?.item.ref, "W1")
        appState.activeSessionId = "20261101_w3"  // done: nothing to stop
        XCTAssertNil(appState.workstreamStoppedByComposer)
        appState.activeSessionId = "20261101_other"
        XCTAssertNil(appState.workstreamStoppedByComposer)
    }

    /// A "Needs you" card's approval comes from the plugin, named by its
    /// request; a row without one (or with a requestless one) offers none.
    func testANeedsYouCardReadsItsApprovalFromThePlugin() throws {
        let asked = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W46", "kind": "workstream", "status": "needs_you", "session_id": "20261101_w46",
            "actions": ["send", "stop"],
            "approval": ["request_id": "appr-2", "command": "rm -f /tmp/conduit-approval-test.txt",
                         "description": "delete a file"],
        ]))
        XCTAssertEqual(asked.approval, BotWorkItem.Approval(requestID: "appr-2",
                                                            command: "rm -f /tmp/conduit-approval-test.txt",
                                                            description: "delete a file"))
        XCTAssertEqual(asked.actions, [.send, .stop])  // approve and deny aren't controls
        let requestless = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W47", "kind": "workstream", "status": "needs_you", "approval": ["command": "rm x"],
        ]))
        XCTAssertNil(requestless.approval)
        // A command the plugin cut, or an empty one, is denied only.
        let cut = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W48", "kind": "workstream", "status": "needs_you",
            "approval": ["request_id": "appr-3", "command": "x…", "description": "", "approvable": false],
        ]))
        XCTAssertEqual(cut.approval?.isApprovable, false)
        let empty = try XCTUnwrap(BotWorkItem(row: [
            "ref": "W49", "kind": "workstream", "status": "needs_you",
            "approval": ["request_id": "appr-4", "command": " \n", "approvable": true],
        ]))
        XCTAssertEqual(empty.approval?.isApprovable, false)
        XCTAssertEqual(asked.approval?.isApprovable, true)
    }

    /// The workstreams a Bot Chat reply names become links to their chats
    /// (Eric 2026-11-03): only refs the work list has, never in code, a
    /// link's text, a path or a longer word.
    func testWorkRefsABotChatReplyNamesBecomeLinks() {
        let chats: (String) -> URL? = { ref in
            ["W50": "a", "W51": "b"][ref].map { URL(string: "conduit://session/\($0)?profile=furina")! }
        }
        XCTAssertEqual(
            BotWorkLinks.linkingNamedRefs("The lookups were in **W50** and W51, not W9.", chats: chats),
            "The lookups were in **[W50](conduit://session/a?profile=furina)** and "
                + "[W51](conduit://session/b?profile=furina), not W9.")
        let untouched = "Run `echo W50` in /tmp/W50, see [W50](conduit://session/a) or XW50 and W500."
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs(untouched, chats: chats), untouched)
        // Inside a link, its address, a bare URL or a file name: still as written.
        let links = "See [the W50 notes](https://x.dev/a), [docs](https://x.dev/search?q=W50), "
            + "https://x.dev/?ref=W51 <https://x.dev/W50> and W50.txt."
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs(links, chats: chats), links)
        // Code as the cards read it: a span holding a shorter run, a ~~~ block; a stray backtick quotes nothing.
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs("See ``W50 ` b`` and W51.", chats: chats),
                       "See ``W50 ` b`` and [W51](conduit://session/b?profile=furina).")
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs("~~~\nW50\n~~~", chats: chats), "~~~\nW50\n~~~")
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs("A ` stray, then W51.", chats: chats),
                       "A ` stray, then [W51](conduit://session/b?profile=furina).")
        // A sentence that ends on one still links it.
        XCTAssertEqual(BotWorkLinks.linkingNamedRefs("It was W51.", chats: chats),
                       "It was [W51](conduit://session/b?profile=furina).")
        XCTAssertTrue(BotWorkLinks.mayNameWork("Done in W3."))
        XCTAssertFalse(BotWorkLinks.mayNameWork("Nothing running. Weather is fine."))
    }

    /// A tap on a kept ref's link among the words mends it with the list as
    /// it is at the tap, though the row was drawn before the list loaded
    /// (issue 4294); a link the row didn't draw from a work link goes as is.
    func testATapOnAKeptRefsLinkMendsItWithTheListAsItIsNow() throws {
        let written = try XCTUnwrap(BotWorkLinks.split(
            "In motion: [Open W32](conduit://session/local-8e11e4767d55f0ce9692dc3ea899f893153eceebc4ef66c1)")?.links.first)
        var items: [BotWorkItem] = []
        let kept: (BotWorkLinks.Link) -> URL = { BotWorkLinks.target($0, items: items, listDashboard: nil).url }
        let drawn = BotWorkLinks.drawn([written], kept: kept)
        XCTAssertEqual(Array(drawn.keys), [written.url], "drawn before the list loaded: as written")
        items = [try XCTUnwrap(BotWorkItem(row: [
            "ref": "W32", "kind": "workstream", "status": "running",
            "session_id": "local-8e11e4767d55f0ce9692dc3ea839017b33e4848fa899f893153eceebc4ef66c1"]))]
        let tapped = try XCTUnwrap(BotWorkLinks.tapped(written.url, drawn: drawn, kept: kept))
        guard case .session(let id, _, _) = ConduitAppLink(url: tapped) else { return XCTFail("not a chat link") }
        XCTAssertEqual(id, "local-8e11e4767d55f0ce9692dc3ea839017b33e4848fa899f893153eceebc4ef66c1")
        XCTAssertNil(BotWorkLinks.tapped(try XCTUnwrap(URL(string: "https://example.com")), drawn: drawn, kept: kept))
    }

    /// A work link the bot copied with a wrong id (Furina's W32 lost 16
    /// characters from the middle of its id) opens the workstream its ref
    /// names in the bot's list; one whose id is listed opens as written.
    func testAWorkLinkWithAMiscopiedIDOpensTheWorkstreamItsRefNames() throws {
        let items = [
            try XCTUnwrap(BotWorkItem(row: ["ref": "W32", "kind": "workstream", "status": "running",
                                            "session_id": "local-8e11e4767d55f0ce9692dc3ea839017b33e4848fa899f893153eceebc4ef66c1"])),
            try XCTUnwrap(BotWorkItem(row: ["ref": "W31", "kind": "workstream", "status": "done",
                                            "session_id": "20261129_w31"])),
        ]
        let bad = try XCTUnwrap(BotWorkLinks.split(
            "In motion: [Open W32](conduit://session/local-8e11e4767d55f0ce9692dc3ea899f893153eceebc4ef66c1)")?.links.first)
        let fixed = BotWorkLinks.target(bad, items: items, listDashboard: nil)
        XCTAssertEqual(fixed.sessionID, "local-8e11e4767d55f0ce9692dc3ea839017b33e4848fa899f893153eceebc4ef66c1")
        XCTAssertEqual(fixed.ref, "W32")
        guard case .session(let id, _, _) = ConduitAppLink(url: fixed.url) else { return XCTFail("not a chat link") }
        XCTAssertEqual(id, fixed.sessionID)
        let listed = try XCTUnwrap(BotWorkLinks.split("[Open W32](conduit://session/20261129_w31)")?.links.first)
        XCTAssertEqual(BotWorkLinks.target(listed, items: items, listDashboard: nil), listed, "an id the list has opens as written")
        let unknown = try XCTUnwrap(BotWorkLinks.split("[Open W99](conduit://session/nowhere)")?.links.first)
        XCTAssertEqual(BotWorkLinks.target(unknown, items: items, listDashboard: nil), unknown, "a ref the list lacks opens as written")
        // A dashboard the link was written with stays with the mended link (notifier issue 1164),
        // mended only from a list read on that dashboard.
        let vps = "8F6B2C1E-0A3D-4E5F-9A7B-1C2D3E4F5A6B"
        let elsewhere = ConduitAppLink.session(id: "local-8e11e4767d55f0ce", profile: "nahida", dashboard: vps).url
        let far = try XCTUnwrap(BotWorkLinks.split("[Open W32](\(elsewhere.absoluteString))")?.links.first)
        guard case .session(_, let profile, let dashboard) = ConduitAppLink(url: BotWorkLinks.target(far, items: items, listDashboard: vps).url) else {
            return XCTFail("not a chat link")
        }
        XCTAssertEqual(profile, "nahida")
        XCTAssertEqual(dashboard, vps)
        // Another dashboard's list, or one of no known dashboard, leaves it as written.
        XCTAssertEqual(BotWorkLinks.target(far, items: items, listDashboard: "0D1E2F3A-4B5C-6D7E-8F90-A1B2C3D4E5F6"), far)
        XCTAssertEqual(BotWorkLinks.target(far, items: items, listDashboard: nil), far)
    }

    /// A Bot Chat reply's links to its work become cards under it; other
    /// links stay in its words.
    func testWorkLinksInABotChatReplyBecomeCards() throws {
        let text = "Started W46 to create and delete the file. [Open W46](conduit://session/20261101_w46?profile=furina) "
            + "See [the docs](https://example.com) too."
        let split = try XCTUnwrap(BotWorkLinks.split(text))
        XCTAssertEqual(split.text, "Started W46 to create and delete the file. See [the docs](https://example.com) too.")
        XCTAssertEqual(split.links.map(\.ref), ["W46"])
        XCTAssertEqual(split.links.first?.sessionID, "20261101_w46")
        XCTAssertEqual(split.links.first?.profile, "furina")
        let two = try XCTUnwrap(BotWorkLinks.split(
            "W1 is done ([Open W1](conduit://session/a)), W2 too [W2](conduit://session/b)."))
        XCTAssertEqual(two.text, "W1 is done, W2 too.")
        XCTAssertEqual(two.links.map(\.ref), ["W1", "W2"])
        XCTAssertNil(BotWorkLinks.split("Open [the file](conduit://file?path=/tmp/x)"))
        XCTAssertNil(BotWorkLinks.split("No links here."))
        // Only the link's own place changes: code elsewhere stays as written.
        let code = try XCTUnwrap(BotWorkLinks.split("Run `ls -a .` then f() , see [Open W3](conduit://session/c)"))
        XCTAssertEqual(code.text, "Run `ls -a .` then f() , see [W3](conduit://session/c)")
        // Desktop's reference after each link (notifier: workstreams open in
        // Hermes Desktop from it) is left out with the link.
        let desktop = try XCTUnwrap(BotWorkLinks.split(
            "W12 is waiting on you ([Open W12](conduit://session/20261103_w12?profile=furina) @session:furina/20261103_w12)."))
        XCTAssertEqual(desktop.text, "W12 is waiting on you.")
        XCTAssertEqual(desktop.links.map(\.sessionID), ["20261103_w12"])
        // Without a work link, a reference stays a chat link (HermesSessionReference).
        XCTAssertNil(BotWorkLinks.split("Open it here: @session:20261103_w12"))
        // Only the one right after a work link goes: one in code, or another
        // chat's, stays as written.
        let other = try XCTUnwrap(BotWorkLinks.split(
            "Join with `hermes open @session:furina/w12`, see @session:old1 or [Open W3](conduit://session/c)"))
        XCTAssertEqual(other.text, "Join with `hermes open @session:furina/w12`, see @session:old1 or [W3](conduit://session/c)")
        // Another session's reference right after a work link, or one after
        // an ordinary chat link, stays too.
        let unrelated = try XCTUnwrap(BotWorkLinks.split(
            "See [an earlier chat](conduit://session/old) @session:old and [Open W3](conduit://session/c) @session:furina/other"))
        XCTAssertEqual(unrelated.text,
                       "See [an earlier chat](conduit://session/old) @session:old and [W3](conduit://session/c) @session:furina/other")
        // A bot that words the link with its title (Zhongli 2026-11-07) still gets the card, Desktop's reference
        // going with it; a title that only mentions a ref further in stays a link.
        let titled = try XCTUnwrap(BotWorkLinks.split(
            "The build is commissioned — [W7: Provision OmniRoute LXC on seele](conduit://session/20261107_w7?profile=zhongli) "
                + "@session:zhongli/20261107_w7. The rite as ordered."))
        XCTAssertEqual(titled.text, "The build is commissioned — [W7](conduit://session/20261107_w7?profile=zhongli). The rite as ordered.")
        XCTAssertEqual(titled.links.map(\.ref), ["W7"])
        XCTAssertEqual(titled.links.first?.profile, "zhongli")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Done: [W8 — Rotate keys](conduit://session/w8)")).links.map(\.ref), ["W8"])
        XCTAssertNil(BotWorkLinks.split("See [the notes from W7](conduit://session/w7)"))
        // A link quoted in code stays there as written, as on the desktop (Eric 2026-11-20).
        XCTAssertNil(BotWorkLinks.split("The format is `[Open W3](conduit://session/c) @session:furina/c`."))
        XCTAssertNil(BotWorkLinks.split("Like this:\n```\n[Open W3](conduit://session/c)\n```"))
        XCTAssertNil(BotWorkLinks.split("See ``a ` [Open W3](conduit://session/c) b`` for it."))
        // A fence only opens at a line's start, and a stray backtick quotes nothing.
        let stray = try XCTUnwrap(BotWorkLinks.split("Use ```lang to open a fence, or a ` alone.\n\n[Open W3](conduit://session/c)"))
        XCTAssertEqual(stray.links.map(\.ref), ["W3"])
        // Fences as MarkdownText reads them: a ~~~ block, a ```` block showing a ``` line, a line with words after
        // the marks that closes nothing, and a fence in a quote.
        XCTAssertNil(BotWorkLinks.split("~~~\n[Open W3](conduit://session/c)\n~~~"))
        XCTAssertNil(BotWorkLinks.split("````\n```\n[Open W3](conduit://session/c)\n```\n````"))
        XCTAssertNil(BotWorkLinks.split("```\n``` not a closer\n[Open W3](conduit://session/c)\n```"))
        XCTAssertNil(BotWorkLinks.split("> ```\n> [Open W3](conduit://session/c)\n> ```"))
        // A code span in a link's own title leaves it a card.
        let codeTitled = try XCTUnwrap(BotWorkLinks.split("Done: [W7: fix the `nil` crash](conduit://session/w7)."))
        XCTAssertEqual(codeTitled.links.map(\.ref), ["W7"])
        // A CRLF fence closes, and a reference quoted after a link in prose stays, with the card.
        let crlf = try XCTUnwrap(BotWorkLinks.split("```\r\ncode\r\n```\r\n[Open W3](conduit://session/c)"))
        XCTAssertEqual(crlf.links.map(\.ref), ["W3"])
        let quotedRef = try XCTUnwrap(BotWorkLinks.split("[Open W3](conduit://session/c) `@session:p/c` more"))
        XCTAssertEqual(quotedRef.text, "`@session:p/c` more")
        XCTAssertEqual(quotedRef.links.map(\.ref), ["W3"])
        // A code span in a titled link's label: the card, and Desktop's reference after it goes.
        let titledRef = try XCTUnwrap(BotWorkLinks.split("Done: [W7: fix the `nil` crash](conduit://session/w7) @session:p/w7."))
        XCTAssertEqual(titledRef.text, "Done: [W7](conduit://session/w7).")
        XCTAssertEqual(titledRef.links.map(\.ref), ["W7"])
        // A span opening in the link's title and closing after the reference quotes it: it stays as written.
        let spanRef = try XCTUnwrap(BotWorkLinks.split("Done: [W7: `note](conduit://session/w7) @session:p/w7`"))
        XCTAssertTrue(spanRef.text.contains("@session:p/w7`"), spanRef.text)
        XCTAssertEqual(spanRef.links.map(\.ref), ["W7"])
        // A CRLF blank line ends a paragraph, so a stray backtick before it quotes nothing after.
        let crlfSpan = try XCTUnwrap(BotWorkLinks.split("`note\r\n\r\n[Open W3](conduit://session/c)`"))
        XCTAssertEqual(crlfSpan.links.map(\.ref), ["W3"])
    }

    /// A work link a sentence reads through leaves its ref in the words, still
    /// a link to the chat it was written for, and its card (desktop issue
    /// 1519); one standing alone is card only.
    func testAWorkLinkASentenceReadsThroughKeepsItsRef() throws {
        let sent = try XCTUnwrap(BotWorkLinks.split(
            "I sent the fix to [Open W53](conduit://session/w53?profile=furina) @session:furina/w53."))
        XCTAssertEqual(sent.text, "I sent the fix to [W53](conduit://session/w53?profile=furina).")
        XCTAssertEqual(sent.links.map(\.ref), ["W53"])
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split(
            "- Kai took it: [W8 — Rotate keys](conduit://session/w8) and is on it.")).text,
                       "- Kai took it: [W8](conduit://session/w8) and is on it.")
        // Alone on its line or in a list item, after a full stop, in its own "(…)", or beside its ref named in the
        // words: card only.
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off.\n\n- [Open W53](conduit://session/w53)")).text,
                       "Handed off.\n\n-")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off. [Open W53](conduit://session/w53)")).text, "Handed off.")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off ([Open W53](conduit://session/w53)).")).text, "Handed off.")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off ( [Open W53](conduit://session/w53) ).")).text, "Handed off.")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("**Handed off.** [Open W53](conduit://session/w53)")).text,
                       "**Handed off.**")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("He said \"Done.\" [Open W53](conduit://session/w53)")).text,
                       "He said \"Done.\"")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("送りました。[Open W53](conduit://session/w53)")).text, "送りました。")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off (all done.) [Open W53](conduit://session/w53)")).text,
                       "Handed off (all done.)")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("Handed off (\t[Open W53](conduit://session/w53)).")).text, "Handed off.")
        // The kept words open the chat its card opens: ChatView mends a miscopied id and names a far chat's dashboard.
        let mended = try XCTUnwrap(BotWorkLinks.split("I sent the fix to [Open W32](conduit://session/trunc?profile=furina).") { link in
            XCTAssertEqual(link.sessionID, "trunc")
            return ConduitAppLink.session(id: "20261129_w32", profile: link.profile, dashboard: "far").url
        })
        XCTAssertEqual(mended.text, "I sent the fix to [W32](\(ConduitAppLink.session(id: "20261129_w32", profile: "furina", dashboard: "far").url.absoluteString)).")
        XCTAssertEqual(mended.links.map(\.sessionID), ["trunc"], "the card keeps the link as written; its open mends it")
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split("W53 has the fix: [Open W53](conduit://session/w53)")).text,
                       "W53 has the fix:")
        // Two links on one line read as cards, not a sentence.
        XCTAssertEqual(try XCTUnwrap(BotWorkLinks.split(
            "[Open W1](conduit://session/a) [Open W2](conduit://session/b)")).text, "")
    }

    /// A read asked for after an action, while one was under way, makes
    /// that read go again once, and only once.
    @MainActor
    func testAReadAfterAnActionGoesAgainOnce() {
        let store = BotWorkStore()
        XCTAssertTrue(store.beginReading("furina"))
        XCTAssertFalse(store.takeReadAgain("furina"))
        store.readAgain("furina")
        XCTAssertTrue(store.takeReadAgain("furina"))
        XCTAssertFalse(store.takeReadAgain("furina"))
        store.endReading("furina")
    }

    /// Chats, search and All profiles leave a workstream's row out by any
    /// of its ids; a refusal and a tap in flight belong to one bot.
    @MainActor
    func testWorkStoreKeepsEachBotsRowsRefusalsAndTapsApart() throws {
        let store = BotWorkStore()
        store.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        func row(_ id: String, stored: String? = nil) -> SessionSummary {
            SessionSummary(id: id, storedSessionId: stored, alternateIds: [], title: "Chat", model: "Hermes",
                           updatedLabel: "now", lastActivityAt: nil, profile: "furina", source: .chat,
                           isActive: false, isArchived: false, lineageRootId: nil)
        }
        XCTAssertTrue(store.isWorkstream(row("20261101_w2")))
        XCTAssertTrue(store.isWorkstream(row("rt-9", stored: "20261101_w1")))
        XCTAssertFalse(store.isWorkstream(row("20261101_other")))

        XCTAssertTrue(store.begin("W1", profile: "furina"))
        XCTAssertFalse(store.begin("W1", profile: "furina"))
        XCTAssertTrue(store.begin("W1", profile: "nahida"))  // another bot's W1
        XCTAssertTrue(store.isActing("W1", profile: "furina"))
        store.end("W1", profile: "furina")
        XCTAssertFalse(store.isActing("W1", profile: "furina"))
        XCTAssertTrue(store.isActing("W1", profile: "nahida"))

        store.setRefusal("W1 can't continue while it's running.", profile: "furina", ref: "W1")
        XCTAssertNotNil(store.refusal("furina"))  // the panel shows it
        XCTAssertNotNil(store.refusal("furina", ref: "W1"))  // and W1's bar
        XCTAssertNil(store.refusal("furina", ref: "W2"))  // never W2's
        XCTAssertNil(store.refusal("nahida"))

        let mark = store.mark("furina")
        store.noteAction("nahida")
        XCTAssertTrue(store.isCurrent(mark, profile: "furina"))  // another bot's action
        store.noteAction("furina")
        XCTAssertFalse(store.isCurrent(mark, profile: "furina"))  // read before this bot's action
        let beforeSwitch = store.mark("nahida")
        store.clear()
        XCTAssertFalse(store.isCurrent(beforeSwitch, profile: "nahida"))  // read before a server change
        store.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        store.setRefusal("W1 can't continue while it's running.", profile: "furina")

        XCTAssertTrue(store.beginReading("furina"))
        XCTAssertFalse(store.beginReading("furina"))  // the panel shares the strip's read
        store.endReading("furina")
        store.clear()
        XCTAssertNil(store.refusal("furina"))
        XCTAssertFalse(store.isWorkstream(row("20261101_w2")))
    }

    /// Background processes a bot's chats left running (issue 4125,
    /// plugin 0.248.0+): the strip counts them, each card names its own,
    /// and an older plugin that sends neither reads as none.
    func testTheWorkStripCountsBackgroundProcesses() throws {
        let before = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertEqual(before.backgroundCount, 0)
        XCTAssertEqual(before.items.map(\.processCount), [0, 0, 0, 0])
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "background": 3]
        var work = try XCTUnwrap(response["work"] as? [[String: Any]])
        work[0]["processes"] = 1
        work[2]["processes"] = 4  // an ask out has no chat of its own here
        work[3]["processes"] = 2  // a finished workstream can leave one running
        response["work"] = work
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(snapshot.backgroundCount, 3)
        XCTAssertEqual(snapshot.items.map(\.processCount), [1, 0, 0, 2])
        // A Bot Chat's own process with no workstream still shows the strip, which opens the panel.
        var alone = workResponse()
        alone["counts"] = ["working": 0, "needs_you": 0, "ready": 0, "waiting": 0, "background": 1]
        alone["work"] = [[String: Any]]()
        alone["resolved_count"] = 0
        let processesAlone = try XCTUnwrap(BotWorkSnapshot(response: alone, profile: "furina"))
        XCTAssertTrue(processesAlone.items.isEmpty)
        XCTAssertNotNil(processesAlone.stripText)
        alone["counts"] = ["working": 0, "needs_you": 0, "ready": 0, "waiting": 0, "background": 0]
        XCTAssertNil(try XCTUnwrap(BotWorkSnapshot(response: alone, profile: "furina")).stripText)
    }

    func testAQuestionWithChoicesIsAnsweredWithOneAndSaysWhatTheBotGoesAheadWith() throws {
        // Questions that don't pause the turn (notifier 0.189.0+, Eric 2026-11-21).
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "questions": 2]
        response["coordination"] = ["mode": "auto", "items": [
            ["id": "P4", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_400.0,
             "text": "Roll back the deploy?", "status": "open", "answer": "", "why": [], "actions": ["answer"],
             "choices": ["Roll back", "Keep diagnosing", "Roll back"], "recommended": "Roll back",
             "going_ahead": true, "chat": "c1"],
            ["id": "P5", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_500.0,
             "text": "What should the note say?", "status": "open", "answer": "", "why": [], "actions": ["answer"],
             "choices": [], "chat": "c2", "source": "clarify"],
        ]]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let question = try XCTUnwrap(snapshot.coordination?.items.first { $0.id == "P4" })
        XCTAssertEqual(question.choices, ["Roll back", "Keep diagnosing"])
        XCTAssertTrue(question.canAnswer)
        XCTAssertEqual(question.chat, "c1")
        XCTAssertEqual(question.stateText, "Going ahead with “Roll back” unless you pick another")
        // One to answer in words is listed with no buttons.
        let words = try XCTUnwrap(snapshot.coordination?.items.first { $0.id == "P5" })
        XCTAssertTrue(words.answersInWords)
        XCTAssertFalse(words.canAnswer)
        XCTAssertEqual(snapshot.coordination?.openQuestions.map(\.id), ["P4", "P5"])
        let answered = snapshot.answering("P4", with: .choice("Keep diagnosing"))
        let kept = try XCTUnwrap(answered.coordination?.items.first { $0.id == "P4" })
        XCTAssertEqual(kept.status, "answered")
        XCTAssertEqual(kept.stateText, "You picked “Keep diagnosing”")
        XCTAssertEqual(answered.questionCount, 1)
        XCTAssertEqual(BotQuestionAnswer.choice("Keep diagnosing").action, "answer")
        XCTAssertEqual(BotQuestionAnswer.choice("Keep diagnosing").body as? [String: String], ["choice": "Keep diagnosing"])
        XCTAssertEqual(BotQuestionAnswer.approve.action, "approve")
        XCTAssertTrue(BotQuestionAnswer.decline.body.isEmpty)
        // A plugin before 0.195.0 lists no dismiss: none is offered.
        XCTAssertFalse(question.canDismiss)
    }

    func testAnOpenQuestionCanBeDismissedWithNoAnswer() throws {
        // Issue 3105: a question kept on Needs you could only be answered, so a tap to clear it fed the bot an answer.
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "questions": 2]
        response["coordination"] = ["mode": "ask", "items": [
            ["id": "P1", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_400.0,
             "text": "Dinner earlier or later?", "status": "open", "answer": "", "why": [],
             "actions": ["answer", "dismiss"], "choices": ["Earlier", "Later"], "chat": "c1"],
            ["id": "P2", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_500.0,
             "text": "What should the note say?", "status": "open", "answer": "", "why": [],
             "actions": ["answer", "dismiss"], "choices": [], "chat": "c2", "source": "clarify"],
        ]]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let picked = try XCTUnwrap(snapshot.coordination?.items.first { $0.id == "P1" })
        let words = try XCTUnwrap(snapshot.coordination?.items.first { $0.id == "P2" })
        XCTAssertTrue(picked.canDismiss)
        XCTAssertTrue(words.canDismiss)
        XCTAssertEqual(BotQuestionAnswer.dismiss.action, "dismiss")
        XCTAssertTrue(BotQuestionAnswer.dismiss.body.isEmpty)
        // One answered in words has no buttons, and is dismissed all the same.
        let dismissed = snapshot.answering("P2", with: .dismiss)
        let kept = try XCTUnwrap(dismissed.coordination?.items.first { $0.id == "P2" })
        XCTAssertEqual(kept.status, "dismissed")
        XCTAssertEqual(kept.stateText, "You dismissed it")
        XCTAssertFalse(kept.canDismiss)
        XCTAssertEqual(dismissed.questionCount, 1)
        XCTAssertEqual(dismissed.coordination?.openQuestions.map(\.id), ["P1"])
        XCTAssertEqual(dismissed.answering("P2", with: .dismiss), dismissed)  // dismissed once
    }

    func testAnOpenQuestionIsAnsweredInTheUsersOwnWords() throws {
        // Issue 4965: a question with choices took only one of them, so "health refund, but another payee" had no way in.
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "questions": 3]
        response["coordination"] = ["mode": "ask", "items": [
            ["id": "P1", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_400.0,
             "text": "File the transfer as?", "status": "open", "answer": "", "why": [],
             "actions": ["answer", "words", "dismiss"], "choices": ["Other income", "Health refund"], "chat": "c1"],
            ["id": "P2", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_500.0,
             "text": "Archive the receipts?", "status": "open", "answer": "", "why": [],
             "actions": ["approve", "decline", "dismiss"], "choices": [], "chat": "c2"],
            ["id": "P3", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_600.0,
             "text": "What should the note say?", "status": "open", "answer": "", "why": [],
             "actions": ["answer", "words", "dismiss"], "choices": [], "chat": "c3", "source": "clarify"],
        ]]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let items = try XCTUnwrap(snapshot.coordination?.items)
        XCTAssertEqual(items.map(\.canAnswerInOwnWords), [true, false, true])  // a plugin before 0.306.0 lists no words
        XCTAssertEqual(BotQuestionAnswer.words("Health refund, other payee").action, "words")
        XCTAssertEqual(BotQuestionAnswer.words("Health refund, other payee").body as? [String: String],
                       ["text": "Health refund, other payee"])
        let answered = snapshot.answering("P1", with: .words("Health refund, other payee"))
        let kept = try XCTUnwrap(answered.coordination?.items.first { $0.id == "P1" })
        XCTAssertEqual(kept.status, "answered")
        XCTAssertEqual(kept.stateText, "You answered “Health refund, other payee”")
        XCTAssertFalse(kept.canAnswerInOwnWords)
        XCTAssertEqual(answered.coordination?.openQuestions.map(\.id), ["P2", "P3"])
        // A kept clarify with no choices, answered in words: it leaves the list and the counts at once.
        let inWords = answered.answering("P3", with: .words("Ship it Friday"))
        let note = try XCTUnwrap(inWords.coordination?.items.first { $0.id == "P3" })
        XCTAssertEqual(note.status, "answered")
        XCTAssertEqual(note.stateText, "You answered “Ship it Friday”")
        XCTAssertEqual(inWords.coordination?.openQuestions.map(\.id), ["P2"])
        XCTAssertEqual(inWords.questionCount, answered.questionCount - 1)
    }

    func testAYesOrNoThatAlsoTakesWordsStaysAYesOrNo() throws {
        // Issue 4994: a question whose only answer is words is never a yes or no; one listing approve and decline too still is.
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "questions": 1]
        response["coordination"] = ["mode": "ask", "items": [
            ["id": "P1", "kind": "proposal", "ref": "", "title": "", "at": 1_800_000_400.0,
             "text": "Archive the receipts?", "status": "open", "answer": "", "why": [],
             "actions": ["approve", "decline", "words", "dismiss"], "choices": [], "chat": "c1"],
        ]]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        let question = try XCTUnwrap(snapshot.coordination?.items.first { $0.id == "P1" })
        XCTAssertFalse(question.answersInWords)
        XCTAssertTrue(question.canAnswer)
        XCTAssertTrue(question.canAnswerInOwnWords)
        XCTAssertEqual(snapshot.coordination?.openQuestions.map(\.id), ["P1"])
    }

    func testAnOpenQuestionNeedsTheUserAndATapAnswersIt() throws {
        // Under Ask Me First the Bot Chat's question waited with no sign of it and nowhere to answer (Eric 2026-11-13).
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1, "questions": 2]
        response["coordination"] = ["mode": "ask", "items": [
            ["id": "P3", "kind": "proposal", "ref": "W1", "refs": ["W1"], "title": "Login bug", "at": 1_800_000_300.0,
             "text": "Stop W1", "status": "open", "answer": "", "why": [], "actions": ["approve", "decline"]],
            ["id": "P2", "kind": "proposal", "ref": "W2", "title": "Deploy", "at": 1_800_000_200.0,
             "text": "Move W2 to v2", "status": "open", "answer": "", "why": [], "actions": ["approve", "decline"]],
            ["id": "P1", "kind": "proposal", "ref": "W2", "title": "Deploy", "at": 1_800_000_100.0,
             "text": "Pause W2", "status": "declined", "answer": "", "why": [], "actions": []],
            ["id": "E5", "kind": "flag", "ref": "W1", "title": "Login bug", "at": 1_800_000_050.0,
             "text": "W1 found v1 is gone", "with": ["W2"], "woke": true, "why": [], "actions": ["approve", "decline"]],
        ]]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(snapshot.questionCount, 2)
        XCTAssertEqual(snapshot.needsYouCount, 3)  // the workstream that needs them, and the two questions
        // Oldest first, and only what can be answered here: not an answered one, nor a flag.
        XCTAssertEqual(snapshot.coordination?.openQuestions.map(\.id), ["P2", "P3"])
        let answered = snapshot.answering("P2", approved: true)
        XCTAssertEqual(answered.questionCount, 1)
        XCTAssertEqual(answered.needsYouCount, 2)
        XCTAssertEqual(answered.coordination?.openQuestions.map(\.id), ["P3"])
        let kept = try XCTUnwrap(answered.coordination?.items.first { $0.id == "P2" })
        XCTAssertEqual(kept.stateText, "You approved")
        XCTAssertFalse(kept.canAnswer)
        XCTAssertEqual(answered.answering("P2", approved: false), answered)  // answered once
        XCTAssertEqual(answered.answering("P3", approved: false).coordination?.items.first?.stateText, "You declined")
        XCTAssertEqual(answered.answering("P3", approved: false).needsYouCount, 1)
        // A plugin before 0.168.0 takes no answer and counts none: its questions stay in the Coordination list.
        var older = response
        older["counts"] = ["working": 1, "needs_you": 1, "ready": 0, "waiting": 1]
        older["coordination"] = ["mode": "ask", "items": [
            ["id": "P2", "kind": "proposal", "ref": "W2", "title": "Deploy", "at": 1_800_000_200.0,
             "text": "Move W2 to v2", "status": "open", "answer": "", "why": []],
        ]]
        let before = try XCTUnwrap(BotWorkSnapshot(response: older, profile: "furina"))
        XCTAssertEqual(before.needsYouCount, 1)
        XCTAssertEqual(before.coordination?.openQuestions, [])
        XCTAssertEqual(before.answering("P2", approved: true), before)
        // The Bot Chat's own step for it reads as what it did, not its tool's name.
        let asked = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_propose", input: #"{"text": "Stop W1", "ref": "W1"}"#, output: #"{"ok": true, "id": "P3"}"#
        ))
        XCTAssertEqual(asked.title(running: false), "Asked you")
        let recorded = try XCTUnwrap(BotWorkCall.parse(
            toolName: "tool_call", input: #"{"name": "work_propose", "arguments": {"id": "P3", "answer": "approved"}}"#,
            output: #"{"ok": true, "id": "P3", "status": "approved"}"#
        ))
        XCTAssertEqual(recorded.title(running: false), "Kept your answer")
        let refused = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_propose", input: #"{"text": "Stop W1", "ref": "W1"}"#,
            output: #"{"ok": false, "error": "already_asked"}"#
        ))
        XCTAssertNil(refused.title(running: false))
    }

    func testAWorkListThatCouldNotBeReadSaysSoUntilOneIs() throws {
        // The Work panel span for good when its first read failed.
        let store = BotWorkStore()
        XCTAssertFalse(store.couldNotRead("furina"))
        store.noteUnread("furina")
        XCTAssertTrue(store.couldNotRead("furina"))
        store.retryReading("furina")  // Try Again: it waits again
        XCTAssertFalse(store.couldNotRead("furina"))
        store.noteUnread("furina")
        store.set(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")))
        XCTAssertFalse(store.couldNotRead("furina"))
        store.noteUnread("furina")  // a later read that fails keeps the list shown
        XCTAssertFalse(store.couldNotRead("furina"))
        store.clear()
        store.noteUnread("furina")
        store.clear()
        XCTAssertFalse(store.couldNotRead("furina"))
    }

    func testWorkToolCallsDrawAsWorkCards() throws {
        let started = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_start",
            input: #"{"title": "Login bug", "instructions": "Find out why"}"#,
            output: #"{"ok": true, "ref": "W3", "title": "Login bug", "link": "[Open W3](conduit://session/20261101_w3?profile=furina)"}"#
        ))
        XCTAssertEqual(started.tool, .start)
        XCTAssertEqual(started.ref, "W3")
        XCTAssertEqual(started.sessionID, "20261101_w3")
        XCTAssertEqual(started.profile, "furina")
        XCTAssertNotNil(started.title(running: false))
        // Behind Tool Search the model calls it through tool_call.
        let bridged = try XCTUnwrap(BotWorkCall.parse(
            toolName: "tool_call",
            input: #"{"name": "work_send", "arguments": {"ref": "w1", "text": "Also the logs"}}"#,
            output: nil
        ))
        XCTAssertEqual(bridged.tool, .send)
        XCTAssertEqual(bridged.ref, "W1")
        XCTAssertEqual(bridged.text, "Also the logs")
        // A refusal keeps the step's own words.
        let refused = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_stop", input: #"{"ref": "W9"}"#, output: #"{"ok": false, "error": "no_such_work"}"#
        ))
        XCTAssertNil(refused.title(running: false))
        let unread = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_stop", input: #"{"ref": "W3"}"#, output: "Tool failed: bridge closed"
        ))
        XCTAssertNil(unread.title(running: false))
        let wrapped = try XCTUnwrap(BotWorkCall.parse(
            toolName: "work_stop", input: #"{"ref": "W3"}"#, output: #"{"output": "W3 is not running"}"#
        ))
        XCTAssertNil(wrapped.title(running: false))
        // A note to another bot (notifier issue 2395) names the bot it told.
        let told = try XCTUnwrap(BotWorkCall.parse(
            toolName: "tool_call", input: #"{"name": "work_tell", "arguments": {"bot": "Nahida", "text": "Built."}}"#,
            output: #"{"ok": true, "bot": "Nahida", "note": "Told Nahida. It needs no answer."}"#
        ))
        XCTAssertEqual(told.tool, .tell)
        XCTAssertEqual(told.title(running: false), "Told Nahida")
        XCTAssertEqual(told.text, "Built.")
        XCTAssertNil(BotWorkCall.parse(toolName: "terminal", input: #"{"command": "ls"}"#, output: nil))
        XCTAssertNil(BotWorkCall.parse(toolName: "tool_call", input: #"{"name": "terminal"}"#, output: nil))
    }

    // Edit Bot > Work (M3)

    func testWorkSettingsReadAsThePluginGivesThem() throws {
        let settings = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 3, "max_running_limit": 6, "after_restart": "ask",
            "workstream_approvals": "off", "chat_approvals": "smart", "unavailable": "",
        ]))
        XCTAssertEqual(settings.policy, .lookups)
        XCTAssertEqual(settings.maxRunning, 3)
        XCTAssertEqual(settings.afterRestart, .ask)
        XCTAssertEqual(settings.approvals, .off)
        XCTAssertEqual(settings.chatApprovals, "smart")
        XCTAssertNil(settings.unavailable)
        XCTAssertTrue(settings.isOn)
        // Out of range from an older plugin: held to what the page can show.
        let clamped = try XCTUnwrap(BotWorkSettings(response: ["ok": true, "policy": "off", "max_running": 9,
                                                              "max_running_limit": 6, "unavailable": "plugin host"]))
        XCTAssertEqual(clamped.maxRunning, 6)
        XCTAssertFalse(clamped.isOn)
        XCTAssertEqual(clamped.approvals, .chats)
        XCTAssertEqual(clamped.unavailable, "plugin host")
        XCTAssertNil(BotWorkSettings(response: ["ok": true, "policy": "maybe", "max_running": 2]))
        XCTAssertNil(BotWorkSettings(response: ["ok": false, "policy": "strict", "max_running": 2]))
    }

    func testQuickStepsAreOfferedOnlyWhereThePluginTakesThem() throws {
        // Eric 2026-11-10: how many steps a Quick Things Here turn does itself is the user's pick.
        let older = try XCTUnwrap(BotWorkSettings(response: ["ok": true, "policy": "lookups", "max_running": 2]))
        XCTAssertNil(older.quickSteps)
        XCTAssertTrue(older.quickStepsChoices.isEmpty)
        let newer = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "quick_steps": 5, "quick_steps_choices": [5, 10, 20],
        ]))
        XCTAssertEqual(newer.quickSteps, 5)
        XCTAssertEqual(BotWorkSettingsView.quickStepsChoices(newer).map(\.id), [5, 10, 20])
        XCTAssertEqual(BotWorkSettingsView.quickStepsChoices(newer).map(\.title), ["5", "10", "20"])
        var picked = newer
        picked.quickSteps = 20
        XCTAssertEqual(picked.change(from: newer) as? [String: Int], ["quick_steps": 20])
        XCTAssertTrue(newer.change(from: newer).isEmpty)
        // A count a newer plugin kept still shows as the bot's own.
        var other = newer
        other.quickSteps = 15
        XCTAssertEqual(BotWorkSettingsView.quickStepsChoices(other).map(\.id), [5, 10, 15, 20])
        // A plugin with one count and a bot on another still offers both; a count of 0 is none.
        let single = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "quick_steps": 20, "quick_steps_choices": [5],
        ]))
        XCTAssertEqual(BotWorkSettingsView.quickStepsChoices(single).map(\.id), [5, 20])
        XCTAssertNil(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "quick_steps": 0, "quick_steps_choices": [5, 10],
        ])?.quickSteps)
    }

    func testCoordinationIsOfferedOnlyWhereThePluginKeepsIt() throws {
        // Eric 2026-11-10: how independently the Bot Chat keeps its workstreams in step.
        let older = try XCTUnwrap(BotWorkSettings(response: ["ok": true, "policy": "lookups", "max_running": 2]))
        XCTAssertNil(older.coordination)
        let newer = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
        ]))
        XCTAssertEqual(newer.coordination, .ask)
        var picked = newer
        picked.coordination = .auto
        XCTAssertEqual(picked.change(from: newer) as? [String: String], ["coordination": "auto"])
        XCTAssertTrue(newer.change(from: newer).isEmpty)
        for coordination in BotWorkSettings.Coordination.allCases {
            XCTAssertTrue(BotWorkSettingsView.coordinationCaption(coordination, botName: "Furina").contains("Furina"))
        }
        // Leave alone on a workstream's card, as the plugin offers it.
        let alone = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "status": "running",
                                                    "left_alone": true, "manage": ["pin", "coordinate"]]))
        XCTAssertTrue(alone.isLeftAlone)
        XCTAssertEqual(alone.manage, [.pin, .coordinate])
        let coordinated = try XCTUnwrap(BotWorkItem(row: ["ref": "W2", "kind": "workstream", "status": "running",
                                                          "manage": ["pin", "leave_alone"]]))
        XCTAssertFalse(coordinated.isLeftAlone)
        XCTAssertEqual(coordinated.manage, [.pin, .leaveAlone])
    }

    func testAutomaticUpdatesPerHour() throws {
        func read(_ raw: Any?) throws -> BotWorkSettings {
            var response: [String: Any] = ["ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask"]
            response["auto_send_limit"] = raw
            return try XCTUnwrap(BotWorkSettings(response: response))
        }
        let old = try read(8)
        XCTAssertEqual(BotWorkSettings.autoSendLimits, [4, 8, 16, 32])
        for limit in BotWorkSettings.autoSendLimits {
            var edit = old
            edit.autoSendLimit = limit
            let saved = try read(limit)
            XCTAssertEqual(saved.autoSendLimit, limit)
            XCTAssertTrue(edit.confirmsAutoSendLimit(saved, from: old))
            XCTAssertEqual(edit.change(from: old) as? [String: Int], limit == 8 ? [:] : ["auto_send_limit": limit])
        }
        var edit = old
        edit.autoSendLimit = 32
        XCTAssertFalse(edit.confirmsAutoSendLimit(old, from: old))
        for bad: Any? in [nil, true, 4.5, "16", 24] as [Any?] {
            let unsupported = try read(bad)
            XCTAssertNil(unsupported.autoSendLimit)
            XCTAssertNil(edit.change(from: unsupported)["auto_send_limit"])
            XCTAssertFalse(edit.confirmsAutoSendLimit(unsupported, from: old))
        }
        var unrelated = old
        unrelated.maxRunning = 3
        XCTAssertNil(unrelated.change(from: old)["auto_send_limit"])
        XCTAssertTrue(unrelated.confirmsAutoSendLimit(edit, from: old))
    }

    // Watch budgets: Edit Bot > Work > Coordination's optional hourly limits
    // (reads 1...240 and wakeups 1...120) from a plugin that sends a valid pair.

    func testWatchBudgetParsesPresetsAndBounds() throws {
        let standard = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 30, "wakeups": 12],
        ]))
        XCTAssertEqual(standard.watchBudget, BotWorkSettings.WatchBudget.standard)
        XCTAssertEqual(standard.watchBudget?.preset, .standard)
        XCTAssertEqual(BotWorkSettings.WatchBudget.economy.reads, 10)
        XCTAssertEqual(BotWorkSettings.WatchBudget.economy.wakeups, 4)
        XCTAssertEqual(BotWorkSettings.WatchBudget.standard.reads, 30)
        XCTAssertEqual(BotWorkSettings.WatchBudget.standard.wakeups, 12)
        XCTAssertEqual(BotWorkSettings.WatchBudget.high.reads, 120)
        XCTAssertEqual(BotWorkSettings.WatchBudget.high.wakeups, 48)
        XCTAssertEqual(BotWorkSettings.WatchBudget.economy.preset, .economy)
        XCTAssertEqual(BotWorkSettings.WatchBudget.high.preset, .high)
        let custom = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 45, wakeups: 20))
        XCTAssertEqual(custom.preset, .custom)
        XCTAssertEqual(custom.body as? [String: Int], ["reads": 45, "wakeups": 20])

        // Each bound is independent.
        for pair in [(1, 1), (1, 120), (240, 1), (240, 120), (240, 12), (30, 120)] {
            XCTAssertNotNil(BotWorkSettings.WatchBudget(reads: pair.0, wakeups: pair.1), "\(pair)")
        }
        for pair in [(0, 12), (241, 12), (30, 0), (30, 121), (-1, 12), (30, -1)] {
            XCTAssertNil(BotWorkSettings.WatchBudget(reads: pair.0, wakeups: pair.1), "\(pair)")
        }

        let invalidPairs: [[String: Any]] = [
            ["reads": 0, "wakeups": 12], ["reads": 241, "wakeups": 12],
            ["reads": 30, "wakeups": 0], ["reads": 30, "wakeups": 121],
            ["reads": 30], ["wakeups": 12], [:],
            ["reads": "30", "wakeups": 12], ["reads": 30, "wakeups": "12"],
            ["reads": true, "wakeups": 12], ["reads": 30, "wakeups": false],
            ["reads": 30.5, "wakeups": 12], ["reads": 30, "wakeups": 12.5],
            ["reads": NSNull(), "wakeups": 12],
        ]
        for pair in invalidPairs {
            let parsed = try XCTUnwrap(BotWorkSettings(response: [
                "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
                "watch_budget": pair,
            ]))
            XCTAssertNil(parsed.watchBudget, "\(pair)")
        }
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": "30/12",
        ])).watchBudget)
    }

    func testWatchBudgetChangesAreFullPairsAndRoundTrip() throws {
        let old = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 30, "wakeups": 12],
        ]))
        var custom = old
        custom.watchBudget = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 45, wakeups: 20))
        let change = custom.change(from: old)
        XCTAssertEqual(change["watch_budget"] as? [String: Int], ["reads": 45, "wakeups": 20])
        XCTAssertEqual(change.count, 1)

        // One side moves, the full validated pair still goes.
        var readsOnly = old
        readsOnly.watchBudget = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 31, wakeups: 12))
        XCTAssertEqual(readsOnly.change(from: old)["watch_budget"] as? [String: Int],
                       ["reads": 31, "wakeups": 12])
        XCTAssertTrue(old.change(from: old).isEmpty)

        // Unrelated saves omit watch_budget.
        var unrelated = old
        unrelated.maxRunning = 3
        let unrelatedChange = unrelated.change(from: old)
        XCTAssertEqual(unrelatedChange["max_running"] as? Int, 3)
        XCTAssertNil(unrelatedChange["watch_budget"])
        XCTAssertEqual(unrelatedChange.count, 1)

        let savedResponse = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 45, "wakeups": 20],
        ]))
        XCTAssertEqual(savedResponse.watchBudget, custom.watchBudget)
        XCTAssertTrue(custom.confirmsWatchBudget(savedResponse, from: old))
        XCTAssertTrue(unrelated.confirmsWatchBudget(savedResponse, from: old))

        // Stale, missing or invalid echoes are not a successful save.
        XCTAssertFalse(custom.confirmsWatchBudget(old, from: old))
        let legacyResponse = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
        ]))
        XCTAssertFalse(custom.confirmsWatchBudget(legacyResponse, from: old))
        let invalidResponse = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 241, "wakeups": 20],
        ]))
        XCTAssertFalse(custom.confirmsWatchBudget(invalidResponse, from: old))
        // A legacy host that showed no budget stays accepted.
        XCTAssertTrue(legacyResponse.confirmsWatchBudget(legacyResponse, from: legacyResponse))
    }

    func testWatchBudgetIsHiddenAndNeverSentOnALegacyHost() throws {
        let legacy = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
        ]))
        XCTAssertNil(legacy.watchBudget)
        XCTAssertFalse(BotWorkSettingsView.showsWatchBudget(legacy))
        let invalid = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 0, "wakeups": 12],
        ]))
        XCTAssertNil(invalid.watchBudget)
        XCTAssertFalse(BotWorkSettingsView.showsWatchBudget(invalid))
        // Even if the model were given one, a legacy old state never sends it.
        var sneaky = legacy
        sneaky.watchBudget = .standard
        XCTAssertNil(sneaky.change(from: legacy)["watch_budget"])

        let supported = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 30, "wakeups": 12],
        ]))
        XCTAssertTrue(BotWorkSettingsView.showsWatchBudget(supported))
        var workOff = supported
        workOff.policy = .off
        XCTAssertFalse(BotWorkSettingsView.showsWatchBudget(workOff))
        var coordinationOff = supported
        coordinationOff.coordination = .off
        XCTAssertFalse(BotWorkSettingsView.showsWatchBudget(coordinationOff))
        var coordinationMissing = supported
        coordinationMissing.coordination = nil
        XCTAssertFalse(BotWorkSettingsView.showsWatchBudget(coordinationMissing))
    }

    // MARK: The decision model

    private func decisionResponse(_ route: Any?, _ model: [String: Any]?) -> [String: Any] {
        var response: [String: Any] = ["ok": true, "policy": "lookups", "max_running": 3, "coordination": "auto"]
        response["impact_route"] = route
        response["decision_model"] = model
        return response
    }

    func testDecisionModelNeedsAHostThatTakesOne() throws {
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: decisionResponse(nil, nil))).decision)
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: decisionResponse("on", nil))).decision)
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: decisionResponse("sometimes", ["provider": "a", "model": "b"]))).decision)

        let jev = try XCTUnwrap(BotWorkSettings(response: decisionResponse("on", [
            "provider": "opencode-go", "model": "jev-1.16", "endpoint": "", "format": "systemone", "has_key": false
        ]))?.decision)
        XCTAssertEqual(jev, .init(isOn: true, provider: "opencode-go", model: "jev-1.16", format: .systemone))

        // Hermes' "auto" is the bot's own model, which never decides.
        let unset = try XCTUnwrap(BotWorkSettings(response: decisionResponse("off", ["provider": "auto", "model": "x"]))?.decision)
        XCTAssertEqual(unset, .init(isOn: false))
        XCTAssertNil(unset.formatCaption)
    }

    /// Nothing picked: Hermes chooses the helper, and only a host that
    /// has one says so.
    func testDecisionModelNotPickedIsHermesChoice() throws {
        func model(_ row: [String: Any]) throws -> BotWorkSettings.DecisionModel {
            try XCTUnwrap(BotWorkSettings(response: decisionResponse("on", row))?.decision)
        }
        let automatic = try model(["provider": "", "model": "", "automatic": true])
        XCTAssertTrue(automatic.isAutomatic)
        XCTAssertEqual(automatic.shownModel, "Automatic")
        XCTAssertEqual(try model(["provider": "", "model": ""]).shownModel, "Choose a Model")
        let picked = try model(["provider": "p", "model": "m", "automatic": true])
        XCTAssertFalse(picked.isAutomatic)
        XCTAssertEqual(picked.shownModel, "m")
        XCTAssertEqual(DecisionModelTest(response: ["works": true, "model": ""]).text, "It works: the helper model answered.")
    }

    // MARK: The tip on the helper model

    private func helperSettings(_ more: [String: Any?] = [:]) throws -> BotWorkSettings {
        var response = decisionResponse("on", ["provider": "", "model": "", "automatic": true])
        response["managed_work"] = "on"
        for (key, value) in more { response[key] = value }
        return try XCTUnwrap(BotWorkSettings(response: response))
    }

    func testTheHelperTipIsForABotWhoseHelperWorksUnpicked() throws {
        XCTAssertEqual(try helperSettings().helperUse, .decides)
        XCTAssertNil(try helperSettings(["impact_route": "off"]).helperUse)
        XCTAssertNil(try helperSettings(["coordination": "ask"]).helperUse, "the new way passes findings on only on Automatic")
        XCTAssertNil(try helperSettings(["coordination": "off"]).helperUse)
        XCTAssertNil(try helperSettings(["policy": "off"]).helperUse)
        XCTAssertNil(try helperSettings(["unavailable": "Too old"]).helperUse)
        XCTAssertEqual(try helperSettings(["managed_work": "off"]).helperUse, .reads)
        XCTAssertEqual(try helperSettings(["managed_work": "off", "coordination": "ask"]).helperUse, .reads)
        // Hosts from before either setting don't say, so nothing is claimed.
        XCTAssertNil(try helperSettings(["managed_work": nil]).helperUse)
        XCTAssertNil(try helperSettings(["decision_model": nil]).helperUse)

        let unpicked = try helperSettings()
        XCTAssertEqual([0, 1, 2, 5].map { unpicked.wantsHelperTip(openWork: $0) }, [false, false, true, true])
        XCTAssertFalse(try helperSettings(["decision_model": ["provider": "opencode-go", "model": "jev-1.16"]]).wantsHelperTip(openWork: 5))
        XCTAssertFalse(try helperSettings(["decision_model": ["provider": "", "model": ""]]).wantsHelperTip(openWork: 5), "a host that names no helper")
    }

    func testTheHelperTipCountsOnlyOpenWorkstreamsHermesJustGave() throws {
        func row(_ ref: String, _ status: String, kind: String = "workstream") -> [String: Any] {
            ["ref": ref, "kind": kind, "title": ref, "status": status, "session_id": "s-\(ref)"]
        }
        var snapshot = try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "lookups", "bot": "Furina",
            "work": [row("W1", "running"), row("W2", "waiting"), row("W3", "done"), row("A1", "running", kind: "ask_in"),
                     row("W4", "running").merging(["from_call": "phone"]) { $1 }],
        ], profile: "furina"))
        XCTAssertEqual(HelperModelTip.openWork(snapshot), 2)
        snapshot.isKept = true
        XCTAssertEqual(HelperModelTip.openWork(snapshot), 0, "the phone's copy says nothing yet")
        XCTAssertEqual(HelperModelTip.openWork(nil), 0)
    }

    @MainActor
    func testTheHelperTipStaysAwayOnceDone() throws {
        let suite = "HelperTip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let tip = HelperModelTip(defaults: defaults)
        XCTAssertFalse(tip.isDone)
        tip.finish()
        XCTAssertTrue(tip.isDone)
        XCTAssertTrue(HelperModelTip(defaults: defaults).isDone, "the next launch")
    }

    func testTheHelpersSuggestions() {
        func provider(_ name: String, _ models: [String], current: Bool = false) -> ProviderInfo {
            ProviderInfo(name: name, models: models.map { ModelInfo(id: $0, label: nil, reasoningCapable: false) }, isCurrent: current)
        }
        func ids(_ picks: [HelperModelPicks.Pick]) -> [String] { picks.map { "\($0.provider) \($0.model)" } }
        let providers = [
            provider("openrouter", ["big/one", "typesafe/jev-1.9", "google/gemini-3-flash-image", "google/gemini-3-flash"]),
            provider("opencode-go", ["jev-1.9", "jev-1.16", "jev-next", "glm-5.3", "deepseek-v4.1-flash"]),
            provider("own", ["big-chat", "own-mini"], current: true),
            provider("more", ["x-nano"]),
        ]
        let picks = HelperModelPicks(providers, decides: true)
        XCTAssertEqual(ids(picks.decide), ["openrouter typesafe/jev-1.9", "opencode-go jev-1.16"])
        XCTAssertEqual(ids(picks.chat), ["own own-mini", "openrouter google/gemini-3-flash", "opencode-go deepseek-v4.1-flash"])
        XCTAssertTrue(HelperModelPicks(providers, decides: false).decide.isEmpty, "a helper that writes")
        XCTAssertTrue(HelperModelPicks([provider("elsewhere", ["jev-1.16", "big"])], decides: true).isEmpty, "Conduit couldn't ask it there")
        XCTAssertTrue(["gpt-5-mini", "claude-haiku-4.5", "x/grok-5-fast"].allSatisfy(HelperModelPicks.isSmallChatModel))
        XCTAssertFalse(["minimax-m3", "gemini-3-pro", "gpt-5-mini-tts", "gemini-3-flash-image", "openai/o4-mini-deep-research"].contains(where: HelperModelPicks.isSmallChatModel))

        // Signed out, hidden or unavailable: the next one.
        var go = provider("opencode-go", ["jev-1.16", "jev-1.14", "a-mini", "b-mini"])
        let hidden = HelperModelPicks([go], decides: true) { model, _ in ["jev-1.16", "a-mini"].contains(model) }
        XCTAssertEqual(ids(hidden.decide + hidden.chat), ["opencode-go jev-1.14", "opencode-go b-mini"])
        go.unavailableModels = ["jev-1.16", "a-mini"]
        XCTAssertEqual(HelperModelPicks([go], decides: true), hidden)
        go.isSignedOut = true
        XCTAssertTrue(HelperModelPicks([go], decides: true).isEmpty)
    }

    func testTheHelpersCaptionSaysWhatItDoes() {
        let decides = DecisionModelControls.about(.decides, automatic: true, botName: "Furina")
        XCTAssertTrue(decides.hasPrefix("It only decides who hears about a finding."), decides)
        XCTAssertTrue(decides.hasSuffix("Automatic normally uses Furina’s main chat model."), decides)
        let reads = DecisionModelControls.about(.reads, automatic: false, botName: "Furina")
        XCTAssertFalse(reads.contains("Jev") || reads.contains("Automatic"), reads)
        // The helper's page says the job it was opened for.
        let page = HelperModelJob(use: .decides, botName: "Furina")
        XCTAssertEqual(page.title, "Decision Model")
        XCTAssertTrue(page.caption.hasPrefix("It only decides who hears about a finding."), page.caption)
        XCTAssertEqual(HelperModelJob(use: .reads, botName: "Furina").title, "Watch Model")
    }

    func testDecisionModelSwitchIsTheOnlyPartThePluginIsSent() throws {
        let on = try XCTUnwrap(BotWorkSettings(response: decisionResponse("on", ["provider": "p", "model": "m"])))
        var off = on
        off.passesOnFindings = false
        XCTAssertEqual(off.change(from: on) as? [String: String], ["impact_route": "off"])
        var another = on
        another.decision?.model = "other"
        XCTAssertTrue(another.change(from: on).isEmpty)
        // A host without one is never sent the switch.
        let older = try XCTUnwrap(BotWorkSettings(response: decisionResponse(nil, nil)))
        var tried = older
        tried.passesOnFindings = true
        XCTAssertTrue(tried.change(from: older).isEmpty)
    }

    func testTheNewWayOfWorkingIsSentOnlyWhenItsSwitchMoves() throws {
        func settings(_ value: Any?) throws -> BotWorkSettings {
            var response: [String: Any] = ["ok": true, "policy": "lookups", "max_running": 3]
            response["managed_work"] = value
            return try XCTUnwrap(BotWorkSettings(response: response))
        }
        let off = try settings("off")
        var on = off
        on.usesManagedWork = true
        XCTAssertEqual(on.change(from: off) as? [String: String], ["managed_work": "on"])
        XCTAssertEqual(off.change(from: on) as? [String: String], ["managed_work": "off"])
        XCTAssertTrue(try settings("on").usesManagedWork)
        // A plugin without it, or one that says something else, shows no switch and is sent nothing.
        for value in [nil, "auto", true] as [Any?] {
            let older = try settings(value)
            XCTAssertNil(older.managedWork)
            var tried = older
            tried.usesManagedWork = true
            XCTAssertTrue(tried.change(from: older).isEmpty)
        }
    }

    @MainActor
    func testConduitTurnsTheNewWayOnOncePerHermes() async {
        let app = AppState(loadSavedConnection: false)
        var plugin = NotifierPluginStatus()
        plugin.state = .reported(version: "0.341.0", capabilities: [AppState.managedWorkCapability])
        let home = UUID(), office = UUID()
        var sent: [String] = []
        func connect(_ plugin: NotifierPluginStatus, _ dashboard: UUID?, fails: Bool = false,
                     answer: [String: Any] = ["ok": true, "managed_work_host": "on"]) async {
            await app.turnOnManagedWork(on: plugin, dashboard: dashboard) { path, body in
                XCTAssertEqual(body as? [String: String], ["managed_work_host": "on"])
                sent.append(path)
                if fails { throw URLError(.timedOut) }
                return answer
            }
        }
        await connect(NotifierPluginStatus(), home) // a plugin that hasn't got it
        await connect(plugin, nil)
        await connect(plugin, home, fails: true)
        XCTAssertEqual(sent.count, 1)
        await connect(plugin, home) // asked again after a failure
        await connect(plugin, home)
        await connect(plugin, office)
        XCTAssertEqual(sent, Array(repeating: BotWorkSettingsClient.path, count: 3))
        // Refused in its answer, it's asked again too; a Hermes that chose off has answered.
        let shop = UUID()
        await connect(plugin, shop, answer: ["ok": false, "error": "invalid"])
        await connect(plugin, shop, answer: ["ok": true, "managed_work_host": "off"])
        await connect(plugin, shop)
        XCTAssertEqual(sent.count, 5)
    }

    func testAKeyIsCalledReadableOnlyWhereItIs() {
        for address in ["http://192.168.1.20:9119", "HTTP://hermes.example.com", "http://[fd12:3456::1]:9119"] {
            XCTAssertTrue(ConnectionURLPolicy.isReadableOnTheWay(address), address)
        }
        for address in ["https://hermes.example.com", "http://localhost:9119", "http://127.0.0.1", "http://100.101.102.103:9119",
                        "http://box.tail1234.ts.net", "http://[fd7a:115c:a1e0::1]:9119", ""] {
            XCTAssertFalse(ConnectionURLPolicy.isReadableOnTheWay(address), address)
        }
    }

    func testDecisionModelEnteredByHand() {
        var entry = DecisionModelEntry()
        XCTAssertNotNil(entry.problem)
        entry.model = " gpt-6-luna "
        for address in ["api.openai.com/v1/decisions", "ftp://example.com/x", "https://", "https://me:pw@api.openai.com/v1/decisions"] {
            entry.endpoint = address
            XCTAssertNotNil(entry.problem, address)
        }
        entry.endpoint = " https://api.openai.com/v1/decisions "
        XCTAssertNil(entry.problem)
        // An empty key leaves the saved one alone, so it isn't sent.
        XCTAssertEqual(entry.endpointBody, ["base_url": "https://api.openai.com/v1/decisions"])
        entry.key = " sk-hand "
        XCTAssertEqual(entry.endpointBody, ["base_url": "https://api.openai.com/v1/decisions", "api_key": "sk-hand"])
        let body = entry.setting.assignmentBody(profile: "herta")
        XCTAssertEqual(body["task"] as? String, "conduit_work_watch")
        XCTAssertEqual(body["provider"] as? String, "custom")
        XCTAssertEqual(body["model"] as? String, "gpt-6-luna")
        XCTAssertFalse(String(describing: entry.setting).contains("sk-hand"))
    }

    func testDecisionModelTestSaysWhatHappened() {
        XCTAssertEqual(DecisionModelTest(response: ["works": true, "model": "jev-1.16"]), .init(works: true, text: "It works: jev-1.16 answered."))
        XCTAssertEqual(DecisionModelTest(response: ["works": false, "why": "http-401"]).text, "The provider refused the key.")
        XCTAssertEqual(DecisionModelTest(response: [:]).text, "Couldn’t reach the model.")
    }

    @MainActor
    func testDecisionModelTestAsksTheHostForTheBot() async throws {
        var asked: [(String, String)] = []
        let client = BotWorkSettingsClient(profile: "herta", parameter: "conduit_profile") { path, method, _ in
            asked.append((path, method))
            return ["ok": true, "works": true, "model": "jev-1.16"]
        }
        let answer = try await client.testDecisionModel()
        XCTAssertTrue(answer.works)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked[0].1, "POST")
        XCTAssertTrue(asked[0].0.hasPrefix("/api/plugins/conduit_push/workstreams/test-model?conduit_profile=herta"), asked[0].0)
    }

    func testWatchBudgetPresetsCustomApplyAndCaptions() throws {
        XCTAssertEqual(BotWorkSettingsView.watchBudgetChoices().map(\.id),
                       [.economy, .standard, .high, .custom])
        XCTAssertTrue(BotWorkSettingsView.watchBudgetChoices().allSatisfy { !$0.title.isEmpty })
        XCTAssertEqual(BotWorkSettings.WatchBudget.budget(for: .economy), .economy)
        XCTAssertEqual(BotWorkSettings.WatchBudget.budget(for: .standard), .standard)
        XCTAssertEqual(BotWorkSettings.WatchBudget.budget(for: .high), .high)
        XCTAssertNil(BotWorkSettings.WatchBudget.budget(for: .custom))

        let settings = BotWorkSettings(policy: .lookups, coordination: .ask, watchBudget: .standard)
        let custom = try XCTUnwrap(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 60, wakeups: 20))
        XCTAssertEqual(custom.watchBudget, BotWorkSettings.WatchBudget(reads: 60, wakeups: 20))
        XCTAssertNil(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 0, wakeups: 20))
        XCTAssertNil(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 241, wakeups: 20))
        XCTAssertNil(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 60, wakeups: 0))
        XCTAssertNil(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 60, wakeups: 121))
        XCTAssertNil(BotWorkSettingsView.customBudgetSettings(from: settings, reads: 30, wakeups: 12))

        let limits = BotWorkSettingsView.watchBudgetLimitsCaption()
        XCTAssertTrue(limits.contains("rolling hour"))
        XCTAssertTrue(limits.contains("10 reads") && limits.contains("48 wakeups"))
        let caption = BotWorkSettingsView.watchBudgetCaption()
        XCTAssertTrue(caption.contains("helper model"))
        XCTAssertTrue(caption.contains("Bot Chat"))
        XCTAssertTrue(caption.contains("tokens"))
        XCTAssertTrue(caption.contains("miss checks") && caption.contains("delay alerts"))
        XCTAssertTrue(caption.contains("cap total tokens") && caption.contains("ordinary work completion updates"))
        XCTAssertTrue(caption.contains("run at once") && caption.contains("allowed to do"))
    }

    @MainActor
    /// The steppers' values survive a failed Apply over a saved Custom pair,
    /// so the retry sends the same pair.
    func testAFailedCustomApplyKeepsItsStepsForTheRetry() throws {
        let kept = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 45, wakeups: 20))
        let settings = BotWorkSettings(policy: .lookups, coordination: .ask, watchBudget: kept)
        var draft = WatchBudgetDraft(kept)
        XCTAssertEqual(draft.choice(over: kept), .custom, "a saved Custom pair, before any step")
        draft.reads = 60
        let first = BotWorkSettingsView.customBudgetSettings(from: settings, reads: draft.reads, wakeups: draft.wakeups)

        draft.apply()
        XCTAssertEqual(draft.saving, .custom)
        draft.finished(saved: false)
        draft.committed(kept)

        XCTAssertNil(draft.saving)
        XCTAssertEqual([draft.reads, draft.wakeups], [60, 20])
        XCTAssertEqual(draft.choice(over: kept), .custom)
        let retry = BotWorkSettingsView.customBudgetSettings(from: settings, reads: draft.reads, wakeups: draft.wakeups)
        XCTAssertNotNil(retry)
        XCTAssertEqual(retry, first)

        draft.apply()
        draft.finished(saved: true)
        let saved = try XCTUnwrap(retry?.watchBudget)
        draft.committed(saved)
        XCTAssertFalse(draft.isEditing)
        XCTAssertEqual([draft.reads, draft.wakeups], [60, 20])
        XCTAssertEqual(draft.choice(over: saved), .custom)
    }

    func testAPresetPickShowsWhileItSavesAndGoesBackWhenItFails() {
        var draft = WatchBudgetDraft(.standard)
        XCTAssertNil(draft.pick(.standard, over: .standard), "already that one")
        XCTAssertNil(draft.saving)

        XCTAssertEqual(draft.pick(.high, over: .standard), .high)
        XCTAssertEqual(draft.choice(over: .standard), .high)
        XCTAssertEqual(draft.saving, .high, "shown, not confirmed")
        draft.finished(saved: false)
        XCTAssertEqual(draft.choice(over: .standard), .standard)

        XCTAssertNil(draft.pick(.custom, over: .standard), "Custom saves only on Apply")
        XCTAssertNil(draft.saving)
        XCTAssertEqual(draft.choice(over: .standard), .custom)
        draft.reads = 99
        XCTAssertEqual(draft.pick(.economy, over: .standard), .economy)
        XCTAssertEqual(draft.reads, BotWorkSettings.WatchBudget.standard.reads, "steps not applied go")
    }

    func testWatchBudgetSavesThroughSettingsRouteAndRejectsStaleAnswers() async throws {
        let suite = "BotWorkstreamsWatchBudgetSaveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.isConnected = true
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.320.0", capabilities: [BotWorkSettingsClient.capability, DashboardPath.dashboardProfilesCapability]
        ))

        let old = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 44, "wakeups": 19],
        ]))
        let budget = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 45, wakeups: 20))
        XCTAssertEqual(old.watchBudget?.preset, .custom)
        let new = try XCTUnwrap(BotWorkSettingsView.customBudgetSettings(from: old, reads: 45, wakeups: 20))

        // A deliberate change sends the exact full pair.
        let saveTask = Task { await appState.saveBotWorkSettings(new, from: old, profile: "furina") }
        try await held.waitForRequests(1, method: "POST")
        let payload = try workSettingsPostBody(held, profile: "furina")
        XCTAssertEqual(payload["watch_budget"] as? [String: Int], ["reads": 45, "wakeups": 20])
        XCTAssertEqual(payload.count, 1)

        // A stale answer (the old pair) is refused rather than treated as saved.
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 44, "wakeups": 19],
        ])
        let stale = await saveTask.value
        XCTAssertNil(stale)
        XCTAssertEqual(BotWorkSettingsView.customBudgetSettings(from: old, reads: 45, wakeups: 20), new)

        // A legacy answer with no pair is refused too, then a retry succeeds.
        let legacyTask = Task { await appState.saveBotWorkSettings(new, from: old, profile: "furina") }
        try await held.waitForRequests(2, method: "POST")
        try await held.answer(["ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask"])
        let legacy = await legacyTask.value
        XCTAssertNil(legacy)

        let acceptedTask = Task { await appState.saveBotWorkSettings(new, from: old, profile: "furina") }
        try await held.waitForRequests(3, method: "POST")
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 45, "wakeups": 20],
        ])
        let accepted = await acceptedTask.value
        XCTAssertEqual(accepted?.watchBudget, budget)

        // An unrelated change omits watch_budget and still accepts the echoed pair.
        var unrelated = new
        unrelated.maxRunning = 3
        let unrelatedTask = Task { await appState.saveBotWorkSettings(unrelated, from: new, profile: "furina") }
        try await held.waitForRequests(4, method: "POST")
        let unrelatedPayload = try workSettingsPostBody(held, profile: "furina")
        XCTAssertEqual(unrelatedPayload["max_running"] as? Int, 3)
        XCTAssertNil(unrelatedPayload["watch_budget"])
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 3, "coordination": "ask",
            "watch_budget": ["reads": 45, "wakeups": 20],
        ])
        let unrelatedSaved = await unrelatedTask.value
        XCTAssertEqual(unrelatedSaved?.maxRunning, 3)
        XCTAssertEqual(unrelatedSaved?.watchBudget, budget)
    }

    /// Another limit, or workstreams on or off, changes how many are free:
    /// the old number goes as the save is sent, and the list is read again
    /// whatever came of it. No other setting asks (#5468).
    @MainActor
    func testTheFreeNumberFollowsANewLimit() async throws {
        let suite = "BotWorkstreamsLimitSaveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.isConnected = true
        appState.setNotifierPluginStateForTesting(.reported(version: "0.350.0", capabilities: [
            BotWorkstreamsClient.capability, BotWorkSettingsClient.capability, DashboardPath.dashboardProfilesCapability,
        ]))
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina")))
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "nahida")))
        func free() -> String? { appState.botWork.snapshot("furina")?.freeText }
        XCTAssertEqual(free(), "10 free")
        let old = BotWorkSettings(policy: .lookups, maxRunning: 12)
        var new = old
        new.maxRunning = 2

        // Two hold a place and the limit is now two.
        let save = Task { await appState.saveBotWorkSettings(new, from: old, profile: "furina") }
        try await held.waitForRequests(1, method: "POST")
        XCTAssertNil(free())
        XCTAssertEqual(appState.botWork.snapshot("furina")?.waitingCount, 1, "the rest of the list stays")
        XCTAssertEqual(held.requests(method: "GET").count, 0, "not read before Hermes has the limit")
        // A list read while the save is on its way still counts by the old limit.
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: countedResponse(), profile: "furina")))
        XCTAssertNil(free())
        try await held.answer(["ok": true, "policy": "lookups", "max_running": 2])
        let saved = await save.value
        XCTAssertEqual(saved?.maxRunning, 2)
        try await held.waitForRequests(1, method: "GET")
        XCTAssertNil(free())
        try await held.answer(countedResponse(limit: 2, free: 0))
        for _ in 0..<200 where free() == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(free(), "0 free")

        // One Hermes refused, or never answered, is read again too.
        let again = Task { await appState.saveBotWorkSettings(old, from: new, profile: "furina") }
        try await held.waitForRequests(2, method: "POST")
        XCTAssertNil(free())
        try await held.answer(["error": "no"], status: 500)
        let refused = await again.value
        XCTAssertNil(refused)
        try await held.waitForRequests(2, method: "GET")
        try await held.answer(countedResponse(limit: 2, free: 0))
        for _ in 0..<200 where free() == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(free(), "0 free")

        // Another setting leaves the number and the list alone, as does this bot's for another's.
        var restart = new
        restart.afterRestart = restart.afterRestart == .ask ? .continue : .ask
        let other = Task { await appState.saveBotWorkSettings(restart, from: new, profile: "furina") }
        try await held.waitForRequests(3, method: "POST")
        XCTAssertEqual(free(), "0 free")
        try await held.answer(["ok": true, "policy": "lookups", "max_running": 2])
        _ = await other.value
        XCTAssertEqual(held.requests(method: "GET").count, 2)

        // Unless its answer says another device changed the limit, or turned workstreams on or off, since.
        let elsewhere: [[String: Any]] = [["policy": "off", "max_running": 2], ["policy": "lookups", "max_running": 5]]
        for (sent, change) in elsewhere.enumerated() {
            let unaware = Task { await appState.saveBotWorkSettings(restart, from: new, profile: "furina") }
            try await held.waitForRequests(4 + sent, method: "POST")
            try await held.answer(change.merging(["ok": true]) { $1 })
            _ = await unaware.value
            XCTAssertNil(free())
            try await held.waitForRequests(3 + sent, method: "GET")
            try await held.answer(countedResponse(limit: 5, free: 3))
            for _ in 0..<200 where free() == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(free(), "3 free")
        }
        XCTAssertEqual(appState.botWork.snapshot("nahida")?.freeText, "10 free")
    }

    @MainActor
    func testWatchBudgetSavesStayIsolatedPerBotProfile() async throws {
        let suite = "BotWorkstreamsWatchBudgetIsolationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let held = HeldDashboardRequests(baseURL: "http://127.0.0.1:1")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.installDashboardTicketBridgeForTesting(held.bridge)
        appState.isConnected = true
        appState.setNotifierPluginStateForTesting(.reported(
            version: "0.320.0", capabilities: [BotWorkSettingsClient.capability, DashboardPath.dashboardProfilesCapability]
        ))

        let old = BotWorkSettings(policy: .lookups, maxRunning: 2, coordination: .ask, watchBudget: .standard)
        var furina = old
        furina.watchBudget = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 40, wakeups: 16))
        var nahida = old
        nahida.watchBudget = try XCTUnwrap(BotWorkSettings.WatchBudget(reads: 80, wakeups: 40))

        let furinaTask = Task { await appState.saveBotWorkSettings(furina, from: old, profile: "furina") }
        try await held.waitForRequests(1, method: "POST")
        let furinaBody = try workSettingsPostBody(held, profile: "furina")
        XCTAssertEqual(furinaBody["watch_budget"] as? [String: Int], ["reads": 40, "wakeups": 16])
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 40, "wakeups": 16],
        ])
        let savedFurina = await furinaTask.value
        XCTAssertEqual(savedFurina?.watchBudget, furina.watchBudget)

        let nahidaTask = Task { await appState.saveBotWorkSettings(nahida, from: old, profile: "nahida") }
        try await held.waitForRequests(2, method: "POST")
        let nahidaBody = try workSettingsPostBody(held, profile: "nahida")
        XCTAssertEqual(nahidaBody["watch_budget"] as? [String: Int], ["reads": 80, "wakeups": 40])
        // Nahida's stale answer fails only Nahida's save; Furina's result stays.
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 30, "wakeups": 12],
        ])
        let savedNahida = await nahidaTask.value
        XCTAssertNil(savedNahida)
        XCTAssertEqual(savedFurina?.watchBudget, furina.watchBudget)
        XCTAssertNotEqual(furina.watchBudget, nahida.watchBudget)

        let retry = Task { await appState.saveBotWorkSettings(nahida, from: old, profile: "nahida") }
        try await held.waitForRequests(3, method: "POST")
        try await held.answer([
            "ok": true, "policy": "lookups", "max_running": 2, "coordination": "ask",
            "watch_budget": ["reads": 80, "wakeups": 40],
        ])
        let retried = await retry.value
        XCTAssertEqual(retried?.watchBudget, nahida.watchBudget)
        XCTAssertEqual(savedFurina?.watchBudget, furina.watchBudget)
    }

    func testTheCoordinationListIsReadWithTheLinesBehindEachEntry() throws {
        // Milestone 2 (Eric 2026-11-10): what the Bot Chat did to keep the work in step, and why.
        XCTAssertNil(try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina")).coordination)
        var response = workResponse()
        response["coordination"] = ["mode": "ask", "items": [
            ["id": "P1", "kind": "proposal", "ref": "W2", "title": "Deploy", "at": 1_800_000_300.0,
             "text": "Move W2 to the v2 API", "status": "approved", "answer": "yes, go", "why": []],
            ["id": "E7", "kind": "sent", "ref": "W2", "title": "Deploy", "at": 1_800_000_200.0,
             "text": "v1 is gone, check first", "how": "added to the turn it was working on", "state": "delivered",
             "why": [["ref": "W1", "title": "Login bug", "kind": "found", "text": "v1 returns 410",
                      "at": 1_800_000_000.0],
                     ["ref": "W2", "title": "Deploy", "kind": "user", "text": "Keep v1", "at": 1_800_000_050.0],
                     ["ref": "W1", "kind": "found", "text": "", "at": 1_800_000_060.0]]],
            ["id": "E5", "kind": "flag", "ref": "W1", "title": "Login bug", "at": 1_800_000_100.0,
             "text": "W1 found v1 is gone, and W2 moves to it", "with": ["W2"], "woke": false,
             "why": [["ref": "W1", "title": "Login bug", "kind": "found", "text": "v1 returns 410",
                      "at": 1_800_000_000.0],
                     // A turn's report, which the watch reads too (plugin 0.220.0).
                     ["ref": "W2", "title": "Deploy", "kind": "ended", "text": "Deployed on v1",
                      "at": 1_800_000_090.0]]],
            ["id": "P2", "kind": "proposal", "ref": "W1", "refs": ["W1", "W3", "W1"], "title": "Login bug · Docs",
             "at": 1_800_000_050.0, "text": "Drop v1 in both", "status": "open", "answer": "", "why": []],
            ["id": "E9", "kind": "later", "at": 1_800_000_400.0],
            ["kind": "sent", "at": 1_800_000_400.0],
        ]]
        let list = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")?.coordination)
        XCTAssertEqual(list.mode, "ask")
        XCTAssertEqual(list.items.map(\.id), ["P1", "E7", "E5", "P2"])  // a kind this build doesn't know is left out
        let proposal = list.items[0], sent = list.items[1], flag = list.items[2]
        XCTAssertEqual(proposal.headline, "Asked you about W2")
        XCTAssertEqual(proposal.refs, ["W2"])  // a plugin before 0.158.0 sends only ref
        // One question for related work (plugin 0.158.0+) names each workstream it covers, once.
        XCTAssertEqual(list.items[3].headline, "Asked you about W1, W3")
        XCTAssertEqual(list.items[3].stateText, "No answer yet")
        XCTAssertEqual(proposal.stateText, "You approved")
        XCTAssertEqual(proposal.answer, "yes, go")
        XCTAssertNil(proposal.whyCaption(botName: "Furina"))
        XCTAssertEqual(sent.headline, "Sent to W2")
        XCTAssertEqual(sent.stateText, "In its chat")
        XCTAssertEqual(sent.why.map(\.saidBy), ["W1 found", "You told W2"])  // a line with no words is left out
        XCTAssertEqual(sent.whyCaption(botName: "Furina"), "What was on Furina’s board in the half hour before.")
        XCTAssertEqual(flag.headline, "W1 may affect W2")
        XCTAssertEqual(flag.stateText, "Kept on the board")
        XCTAssertEqual(flag.why.first?.text, "v1 returns 410")
        XCTAssertEqual(flag.why.map(\.saidBy), ["W1 found", "W2 reported"])
        XCTAssertEqual(flag.at, Date(timeIntervalSince1970: 1_800_000_100))
        response["coordination"] = ["mode": "off", "items": []]
        XCTAssertEqual(BotWorkSnapshot(response: response, profile: "furina")?.coordination?.items, [])
    }

    func testEverythingHereIsOfferedOnlyWhereThePluginTakesIt() throws {
        // Notifier issue 619 (Eric 2026-11-08): three choices by what the user notices.
        let older = try XCTUnwrap(BotWorkSettings(response: ["ok": true, "policy": "lookups", "max_running": 2]))
        XCTAssertEqual(older.policies, BotWorkSettings.olderPolicies)
        XCTAssertEqual(BotWorkSettingsView.policyChoices(older).map(\.id), [.lookups, .strict])
        let newer = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "open", "policies": ["off", "strict", "lookups", "open", "later"], "max_running": 2,
        ]))
        XCTAssertEqual(newer.policy, .open)
        XCTAssertTrue(newer.isOn)
        XCTAssertEqual(newer.policies, [.off, .strict, .lookups, .open])
        XCTAssertEqual(BotWorkSettingsView.policyChoices(newer).map(\.id), [.lookups, .open, .strict])
        var picked = newer
        picked.policy = .lookups
        XCTAssertEqual(picked.change(from: newer)["policy"] as? String, "lookups")
        for policy in BotWorkSettings.Policy.allCases {
            XCTAssertFalse(BotWorkSettingsView.policyCaption(policy, botName: "Furina").isEmpty)
        }
    }

    func testAWorkSettingsChangeSendsOnlyWhatChanged() {
        let old = BotWorkSettings(maxRunning: 2)
        XCTAssertEqual(BotWorkSettings().maxRunning, 4)  // the plugin's default (Eric 2026-11-10)
        XCTAssertEqual(old.policy, .lookups)  // the plugin's default (Eric 2026-11-03)
        var toggled = BotWorkSettings(policy: .off)
        toggled.isOnSetting = true
        XCTAssertEqual(toggled.policy, .lookups)  // back on with the default
        var strict = BotWorkSettings(policy: .strict)
        strict.isOnSetting = true
        XCTAssertEqual(strict.policy, .strict)  // a policy already on stays
        strict.isOnSetting = false
        XCTAssertEqual(strict.policy, .off)
        XCTAssertTrue(old.change(from: old).isEmpty)
        var new = old
        new.approvals = .ask
        new.maxRunning = 4
        let change = new.change(from: old)
        XCTAssertEqual(change["workstream_approvals"] as? String, "ask")
        XCTAssertEqual(change["max_running"] as? Int, 4)
        XCTAssertEqual(change.count, 2)
    }

    /// Edit Bot > Work's Workstream Model (Eric 2026-11-03): read from the
    /// plugin, sent as a pick, and null going back to the Bot Chat's own.
    func testTheWorkstreamModelIsReadAndSent() throws {
        let read = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "strict", "max_running": 2,
            "workstream_model": ["model": "claude-sonnet-5-5", "provider": "anthropic"],
        ]))
        XCTAssertEqual(read.workstreamModel, BotWorkSettings.Model(model: "claude-sonnet-5-5", provider: "anthropic"))
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "strict", "max_running": 2, "workstream_model": NSNull(),
        ])).workstreamModel)
        XCTAssertNil(try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "strict", "max_running": 2, "workstream_model": ["model": " "],
        ])).workstreamModel)
        let own = BotWorkSettings()
        var picked = own
        picked.workstreamModel = BotWorkSettings.Model(model: "gpt-5.5")
        let sent = try XCTUnwrap(picked.change(from: own)["workstream_model"] as? [String: Any])
        XCTAssertEqual(sent as? [String: String], ["model": "gpt-5.5"])
        XCTAssertTrue(own.change(from: picked)["workstream_model"] is NSNull)
        XCTAssertEqual(own.change(from: picked).count, 1)
    }

    /// Same as Bot Chat with a reasoning level of its own (Eric
    /// 2026-12-04): read and sent without a model, the provider dropped.
    func testAWorkstreamModelOfOnlyALevelIsReadAndSent() throws {
        let read = try XCTUnwrap(BotWorkSettings(response: [
            "ok": true, "policy": "strict", "max_running": 2,
            "workstream_model": ["reasoning_effort": "high"],
        ]))
        let level = try XCTUnwrap(read.workstreamModel)
        XCTAssertTrue(level.followsBotChat)
        XCTAssertEqual(level.reasoningEffort, "high")
        var picked = BotWorkSettings()
        picked.workstreamModel = BotWorkSettings.Model(model: "", provider: "anthropic", reasoningEffort: "low")
        let sent = try XCTUnwrap(picked.change(from: BotWorkSettings())["workstream_model"] as? [String: String])
        XCTAssertEqual(sent, ["reasoning_effort": "low"])
        XCTAssertNil(BotWorkSettings.Model(["provider": "anthropic"]))
    }

    /// A bot's reasoning is written only when picked for a new bot or
    /// changed on an edited one.
    func testABotsReasoningIsWrittenOnlyWhenPickedOrChanged() {
        var draft = BotEditorDraft()
        XCTAssertNil(draft.reasoningToSave)
        draft.reasoning = "high"
        XCTAssertEqual(draft.reasoningToSave, "high")
        draft.reasoningBaseline = "high"
        XCTAssertNil(draft.reasoningToSave)
        draft.reasoning = "none"
        XCTAssertEqual(draft.reasoningToSave, "none")
    }

    func testTheApprovalsCaptionSaysWhenHermesWontAsk() {
        var settings = BotWorkSettings(approvals: .ask, chatApprovals: "manual")
        let asks = BotWorkSettingsView.approvalsCaption(settings, botName: "Furina")
        XCTAssertTrue(asks.contains("Furina"))
        settings.chatApprovals = "off"
        let off = BotWorkSettingsView.approvalsCaption(settings, botName: "Furina")
        XCTAssertNotEqual(asks, off)
        XCTAssertTrue(off.contains("Hermes"))
        let sameAsChats = BotWorkSettingsView.approvalsCaption(
            BotWorkSettings(approvals: .chats, chatApprovals: "off"), botName: "Furina")
        XCTAssertNotEqual(sameAsChats, BotWorkSettingsView.approvalsCaption(
            BotWorkSettings(approvals: .chats, chatApprovals: "manual"), botName: "Furina"))
    }

    /// Bots Home (Eric 2026-11-03, layout A): Bots is the first tab and
    /// the old Chats tab is Sessions.
    func testBotsComeFirstAndChatsIsSessions() {
        XCTAssertEqual(V2TabLayout.standard.shown, [.bots, .chats, .tasks, .places, .settings])
        XCTAssertEqual(V2TabLayout.standard.first, .bots)
        XCTAssertEqual(V2Tab.chats.title, AppLocalization.string("Sessions"))
    }

    /// Bots Home's order: unset, Hermes' order; a drop moves a bot before
    /// another; a bot the order doesn't name goes at the end, and a hidden
    /// one keeps its place.
    func testTheBotOrderMovesADroppedBotAndKeepsNewOnesLast() {
        let hermes = ["hermes", "furina", "nahida", "atlas"]
        var order = BotOrder()
        XCTAssertEqual(order.arrange(hermes, name: { $0 }), hermes)
        order = order.moving("atlas", before: "furina", shown: hermes)
        XCTAssertEqual(order.arrange(hermes, name: { $0 }), ["hermes", "atlas", "furina", "nahida"])
        // A new bot, and the order saved before it, put it last.
        XCTAssertEqual(order.arrange(["scout"] + hermes, name: { $0 }), ["hermes", "atlas", "furina", "nahida", "scout"])
        // Dropped past the last portrait: the end.
        order = order.moving("hermes", before: nil, shown: ["hermes", "atlas", "furina", "nahida"])
        XCTAssertEqual(order.names, ["atlas", "furina", "nahida", "hermes"])
        // Furina hidden (not shown): Reorder Bots' moves keep her place.
        order = order.moving(fromOffsets: IndexSet(integer: 2), toOffset: 0, shown: ["atlas", "nahida", "hermes"])
        XCTAssertEqual(order.names, ["hermes", "furina", "atlas", "nahida"])
        // Names match whatever their case; a bot dropped on itself stays.
        XCTAssertEqual(order.moving("HERMES", before: "hermes", shown: order.names), order)
        XCTAssertEqual(BotOrder(names: ["a", "A", "", "b"]).names, ["a", "b"])
    }

    /// The bots' order syncs as `bots.order`: an unset order sends nothing,
    /// a set one sends its names, and one from another device is saved.
    @MainActor
    func testTheBotOrderSyncsAsItsNames() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let slot = appState.botOrderSlot
        XCTAssertEqual(slot.key, "bots.order")
        XCTAssertNil(slot.read())
        appState.moveBot("atlas", before: "hermes", shown: ["hermes", "atlas"])
        XCTAssertEqual(slot.read() as? [String], ["atlas", "hermes"])
        slot.write(["furina", "atlas"])
        XCTAssertEqual(appState.botOrder.names, ["furina", "atlas"])
        let key = BotOrder.storageKey(scope: appState.dashboardListsScope)
        XCTAssertEqual(defaults.stringArray(forKey: key), ["furina", "atlas"])
        slot.write(nil)
        XCTAssertTrue(appState.botOrder.isEmpty)
        XCTAssertNil(defaults.stringArray(forKey: key))
    }

    /// Each dashboard keeps its own bots' and rooms' orders, Pinned order,
    /// stars and hidden projects: a switch reads the selected one's, and
    /// connecting there no longer wipes them (Eric, 2026-11-14: switching
    /// between two dashboards reshuffled Bots Home, as the wiped order then
    /// went to the host through Sync across devices).
    @MainActor
    func testEachDashboardKeepsItsOwnOrdersAcrossASwitch() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let conduit = SavedDashboard(id: UUID(), label: "conduit", normalizedURL: "https://conduit.example.test")
        let furina = SavedDashboard(id: UUID(), label: "Furina", normalizedURL: "https://furina.example.test")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: conduit.id, dashboards: [conduit, furina])
        )
        let chat = SessionSummary(id: "chat-1", alternateIds: [], title: "Chat", model: "Hermes", updatedLabel: "",
                                  profile: "default", source: .chat, isActive: false, isArchived: false)
        appState.setBotOrder(BotOrder(names: ["furina", "atlas"]))
        appState.setGroupRoomOrder(BotOrder(names: ["b", "a"], kind: .rooms))
        appState.setPinnedChatOrder(["p2", "p1"], profile: "default")
        appState.setSessionStarred(chat, starred: true, profile: "default")
        let hidden = appState.syncedPreferenceSlots.first { $0.key == "app.hidden_chat_projects" }
        hidden?.write(["work"])
        appState.syncedPreferenceSlots.first { $0.key == HiddenChatSources.syncKey }?.write(["telegram"])

        appState.savedDashboardRegistry.activeDashboardID = furina.id
        XCTAssertTrue(appState.botOrder.isEmpty, "Furina never had conduit's order")
        XCTAssertTrue(appState.groupRoomOrder.isEmpty)
        XCTAssertTrue(appState.pinnedChatOrder.isEmpty)
        XCTAssertFalse(appState.isSessionStarred(chat))
        XCTAssertNil(appState.syncedPreferenceSlots.first { $0.key == "app.hidden_chat_projects" }?.read())
        XCTAssertNil(appState.syncedPreferenceSlots.first { $0.key == HiddenChatSources.syncKey }?.read())
        appState.setBotOrder(BotOrder(names: ["nahida", "raiden"]))
        appState.prepareChatResumeForConnection(to: furina.normalizedURL, dashboardID: furina.id)
        XCTAssertEqual(appState.botOrder.names, ["nahida", "raiden"], "connecting there keeps its order")

        appState.savedDashboardRegistry.activeDashboardID = conduit.id
        appState.prepareChatResumeForConnection(to: conduit.normalizedURL, dashboardID: conduit.id)
        XCTAssertEqual(appState.botOrder.names, ["furina", "atlas"])
        XCTAssertEqual(appState.botOrderSlot.read() as? [String], ["furina", "atlas"], "sync sends conduit's own")
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "a"])
        XCTAssertEqual(appState.pinnedChatOrder.ids(profile: "default"), ["p2", "p1"])
        XCTAssertTrue(appState.isSessionStarred(chat))
        XCTAssertEqual(
            appState.syncedPreferenceSlots.first { $0.key == "app.hidden_chat_projects" }?.read() as? [String],
            ["work"]
        )
        XCTAssertEqual(
            appState.syncedPreferenceSlots.first { $0.key == HiddenChatSources.syncKey }?.read() as? [String],
            ["telegram"]
        )

        // Forgetting one dashboard's (Sign Out, Remove) leaves the other's,
        // and its sync ledger forgets them, so the next sign-in takes the
        // host's copy instead of sending an empty one.
        let controller = SyncedPreferencesController(defaults: defaults)
        let entry = SyncedPreferencesLedgerEntry(lastLocal: ["bots.order": "[\"x\"]", "app.accent": "\"gold\""])
        controller.setLedger(entry, for: "\(furina.id.uuidString)|default")
        controller.setLedger(entry, for: "\(conduit.id.uuidString)|default")
        appState.forgetDashboardLists(dashboardID: furina.id)
        XCTAssertEqual(controller.ledger(for: "\(furina.id.uuidString)|default")?.lastLocal, ["app.accent": "\"gold\""])
        XCTAssertEqual(controller.ledger(for: "\(conduit.id.uuidString)|default")?.lastLocal, entry.lastLocal)
        XCTAssertNil(defaults.stringArray(forKey: BotOrder.storageKey(scope: furina.id.uuidString)))
        XCTAssertEqual(appState.botOrder.names, ["furina", "atlas"])
        appState.forgetDashboardLists(dashboardID: conduit.id)
        XCTAssertTrue(appState.botOrder.isEmpty)
        XCTAssertFalse(appState.isSessionStarred(chat))
        XCTAssertEqual(defaults.dictionary(forKey: HiddenChatProjects.key) as? [String: [String]], [:])
        XCTAssertEqual(defaults.dictionary(forKey: HiddenChatSources.key) as? [String: [String]], [:])
    }

    @MainActor
    func testSignOutWipesReadLedgerFoldedBriefsPinnedCronJobsDismissedRoomsAndNotes() throws {
        let suite = "BotWorkstreamsTests.SignOutWipe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let d1 = UUID()
        let d2 = UUID()
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: d2,
            dashboards: [
                SavedDashboard(id: d1, label: "One", normalizedURL: "https://one.example"),
                SavedDashboard(id: d2, label: "Two", normalizedURL: "https://two.example"),
            ]
        )

        // Seed dashboard-scoped and global caches that must clear on sign-out.
        let ledger1 = ChatReadLedger(seenCounts: ["default": ["s1": 3]], markedUnread: [:], seenTimes: [:], botChatSeenTimes: ["b1": 100])
        let ledger2 = ChatReadLedger(seenCounts: ["default": ["s2": 4]], markedUnread: [:], seenTimes: [:], botChatSeenTimes: ["b2": 200])
        defaults.set(try JSONEncoder().encode(ledger1), forKey: AppState.chatReadLedgerKey(scope: d1.uuidString))
        defaults.set(try JSONEncoder().encode(ledger2), forKey: AppState.chatReadLedgerKey(scope: d2.uuidString))
        defaults.set([d1.uuidString: ["1": ["10": 1.0]], d2.uuidString: ["2": ["20": 2.0]]], forKey: AppState.pulseFoldedBriefsKey)
        defaults.set("default\tcron-1", forKey: "conduit.v2.pinnedCronJobs")
        appState.dismissRoomDraft("room-draft-1")
        appState.dismissRoomInvite("room-invite-1")
        defaults.set(Data("notes".utf8), forKey: appState.localChatNoteCacheKey)
        defaults.set(Data("reviews".utf8), forKey: appState.reviewSummaryCacheKey)

        // Wipe and forget non-active dashboard d1 while d2 remains saved & active.
        appState.wipeOfflineChatCache(dashboardID: d1)
        appState.forgetDashboardLists(dashboardID: d1)

        // d1's dashboard-scoped keys are wiped, while d2's stay intact.
        XCTAssertNil(defaults.data(forKey: AppState.chatReadLedgerKey(scope: d1.uuidString)))
        XCTAssertNotNil(defaults.data(forKey: AppState.chatReadLedgerKey(scope: d2.uuidString)), "Other dashboard's read ledger must stay")
        let remainingBriefs = defaults.dictionary(forKey: AppState.pulseFoldedBriefsKey) as? [String: [String: [String: Double]]]
        XCTAssertNil(remainingBriefs?[d1.uuidString])
        XCTAssertNotNil(remainingBriefs?[d2.uuidString], "Other dashboard's folded briefs must stay")

        // Global / active-dashboard keys stay intact while d2 is still saved & active.
        XCTAssertNotNil(defaults.object(forKey: appState.localChatNoteCacheKey), "Signing out non-active d1 must not wipe active d2's notes")
        XCTAssertNotNil(defaults.object(forKey: appState.reviewSummaryCacheKey), "Signing out non-active d1 must not wipe active d2's review summaries")
        XCTAssertEqual(defaults.string(forKey: "conduit.v2.pinnedCronJobs"), "default\tcron-1", "Global pinned cron jobs stay while another dashboard remains")
        XCTAssertEqual(appState.dismissedRoomDraftIDs, ["room-draft-1"])
        XCTAssertEqual(appState.dismissedRoomInviteIDs, ["room-invite-1"])

        // When only d2 remains (active & last saved dashboard), wiping & forgetting d2 clears its scoped keys AND global keys.
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: d2,
            dashboards: [SavedDashboard(id: d2, label: "Two", normalizedURL: "https://two.example")]
        )
        appState.wipeOfflineChatCache(dashboardID: d2)
        appState.forgetDashboardLists(dashboardID: d2)

        XCTAssertNil(defaults.object(forKey: appState.localChatNoteCacheKey))
        XCTAssertNil(defaults.object(forKey: appState.reviewSummaryCacheKey))
        XCTAssertNil(defaults.data(forKey: AppState.chatReadLedgerKey(scope: d2.uuidString)))
        let afterLastBriefs = defaults.dictionary(forKey: AppState.pulseFoldedBriefsKey) as? [String: [String: [String: Double]]]
        XCTAssertNil(afterLastBriefs?[d2.uuidString])
        XCTAssertNil(defaults.object(forKey: "conduit.v2.pinnedCronJobs"))
        XCTAssertTrue(appState.dismissedRoomDraftIDs.isEmpty)
        XCTAssertTrue(appState.dismissedRoomInviteIDs.isEmpty)

        // Unscoped sign-out (`dashboardID == nil`) also wipes global keys even when multiple dashboards are saved.
        appState.savedDashboardRegistry = SavedDashboardRegistry(
            activeDashboardID: d2,
            dashboards: [
                SavedDashboard(id: d1, label: "One", normalizedURL: "https://one.example"),
                SavedDashboard(id: d2, label: "Two", normalizedURL: "https://two.example"),
            ]
        )
        defaults.set("default\tcron-2", forKey: "conduit.v2.pinnedCronJobs")
        appState.dismissRoomDraft("room-draft-2")
        appState.dismissRoomInvite("room-invite-2")
        defaults.set(Data("notes".utf8), forKey: appState.localChatNoteCacheKey)
        defaults.set(Data("reviews".utf8), forKey: appState.reviewSummaryCacheKey)

        appState.wipeOfflineChatCache(dashboardID: nil)
        appState.forgetDashboardLists(dashboardID: nil)

        XCTAssertNil(defaults.object(forKey: appState.localChatNoteCacheKey))
        XCTAssertNil(defaults.object(forKey: appState.reviewSummaryCacheKey))
        XCTAssertNil(defaults.object(forKey: "conduit.v2.pinnedCronJobs"))
        XCTAssertTrue(appState.dismissedRoomDraftIDs.isEmpty)
        XCTAssertTrue(appState.dismissedRoomInviteIDs.isEmpty)
    }

    /// A phone with no saved dashboard at launch moves the phone-wide copies
    /// to the first dashboard registered, as its appearance does.
    @MainActor
    func testTheFirstDashboardRegisteredTakesThePhoneWideOrders() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["furina", "atlas"], forKey: BotOrder.storageKey)
        // Registering saves the registry to the Keychain: keep it off the real one.
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let id = try XCTUnwrap(appState.resolveDashboardID(forURL: "https://conduit.example.test", registerIfMissing: true))
        XCTAssertEqual(defaults.stringArray(forKey: BotOrder.storageKey(scope: id.uuidString)), ["furina", "atlas"])
        XCTAssertNil(defaults.object(forKey: BotOrder.storageKey))
        appState.savedDashboardRegistry.activeDashboardID = id
        XCTAssertEqual(appState.botOrder.names, ["furina", "atlas"])
    }

    /// The phone-wide copies from before go to the dashboard selected at
    /// launch, and the other dashboards' sync ledgers forget those keys, so
    /// their first sync takes the host's order rather than clearing it.
    @MainActor
    func testThePhoneWideOrdersMoveToTheSelectedDashboard() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let conduit = SavedDashboard(id: UUID(), label: "conduit", normalizedURL: "https://conduit.example.test")
        let furina = SavedDashboard(id: UUID(), label: "Furina", normalizedURL: "https://furina.example.test")
        defaults.set(["furina", "atlas"], forKey: BotOrder.storageKey)
        defaults.set(["b", "a"], forKey: BotOrder.roomStorageKey)
        defaults.set(["default": ["work"], "\(furina.id.uuidString)|default": ["lab"]], forKey: HiddenChatProjects.key)
        let controller = SyncedPreferencesController(defaults: defaults)
        let entry = SyncedPreferencesLedgerEntry(lastLocal: ["bots.order": "[\"x\"]", "app.accent": "\"gold\""])
        controller.setLedger(entry, for: "\(conduit.id.uuidString)|default")
        controller.setLedger(entry, for: "\(furina.id.uuidString)|default")

        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: conduit.id, dashboards: [conduit, furina])
        )
        XCTAssertEqual(appState.botOrder.names, ["furina", "atlas"])
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "a"])
        XCTAssertNil(defaults.object(forKey: BotOrder.storageKey), "the phone-wide copy goes")
        XCTAssertNil(defaults.object(forKey: BotOrder.roomStorageKey))
        XCTAssertEqual(
            defaults.dictionary(forKey: HiddenChatProjects.key) as? [String: [String]],
            ["\(conduit.id.uuidString)|default": ["work"], "\(furina.id.uuidString)|default": ["lab"]]
        )
        XCTAssertEqual(controller.ledger(for: "\(conduit.id.uuidString)|default")?.lastLocal, entry.lastLocal)
        XCTAssertEqual(
            controller.ledger(for: "\(furina.id.uuidString)|default")?.lastLocal, ["app.accent": "\"gold\""],
            "phone-wide preferences keep their ledger"
        )
        appState.savedDashboardRegistry.activeDashboardID = furina.id
        XCTAssertTrue(appState.botOrder.isEmpty)

        // Once only: a later launch leaves the ledgers alone.
        controller.setLedger(entry, for: "\(furina.id.uuidString)|default")
        _ = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: conduit.id, dashboards: [conduit, furina])
        )
        XCTAssertEqual(controller.ledger(for: "\(furina.id.uuidString)|default")?.lastLocal, entry.lastLocal)

        // A switch on an older build wiped the phone-wide copy: with nothing
        // to move, every ledger, the selected dashboard's too, forgets them.
        defaults.removeObject(forKey: AppState.dashboardListsAdoptedKey)
        _ = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: conduit.id, dashboards: [conduit, furina])
        )
        XCTAssertEqual(controller.ledger(for: "\(conduit.id.uuidString)|default")?.lastLocal, ["app.accent": "\"gold\""])
        XCTAssertEqual(controller.ledger(for: "\(furina.id.uuidString)|default")?.lastLocal, ["app.accent": "\"gold\""])
    }

    /// A room being started: bots join once, whatever their case, all or
    /// none up to six; a full room takes no one new; a bot hidden or
    /// deleted meanwhile leaves it.
    func testARoomBeingStartedHoldsSixAndDropsWhatLeaves() {
        var build = BotRoomBuild()
        XCTAssertTrue(build.isEmpty)
        XCTAssertTrue(build.add(["hermes", "furina"]))
        XCTAssertTrue(build.add(["FURINA", "atlas"]))
        XCTAssertEqual(build.names, ["hermes", "furina", "atlas"])
        XCTAssertTrue(build.add(["nahida", "scout", "zed"]))
        XCTAssertTrue(build.isFull)
        // Full: a merge bringing anyone new doesn't fit, one of members does.
        XCTAssertFalse(build.fits(["hermes", "kai"]))
        XCTAssertFalse(build.add(["kai"]))
        XCTAssertTrue(build.fits(["hermes", "atlas"]))
        // Five in, a merge of two new ones doesn't fit, all or none.
        build.remove("ZED")
        XCTAssertFalse(build.add(["kai", "lumi"]))
        XCTAssertEqual(build.names.count, 5)
        XCTAssertEqual(build.pruned(visible: ["Atlas", "hermes", "kai"]).names, ["hermes", "atlas"])
        build.clear()
        XCTAssertTrue(build.isEmpty)
    }

    /// The room being started is named in its bar: what was typed, trimmed,
    /// or the bots' names when nothing was. A retry with the same name and
    /// bots sends the same id (the gateway dedups it); a change, or a room
    /// started over, gets a fresh one. Pruning keeps the name.
    func testARoomBeingStartedIsNamedInItsBarAndRetriesWithItsID() {
        var build = BotRoomBuild()
        build.add(["hermes", "furina"])
        XCTAssertEqual(build.roomName(suggested: "Hermes and Furina"), "Hermes and Furina")
        build.name = "   "
        XCTAssertEqual(build.roomName(suggested: " Hermes and Furina "), "Hermes and Furina")
        build.name = "  Trip planning "
        XCTAssertEqual(build.roomName(suggested: "Hermes and Furina"), "Trip planning")
        let inputs = GroupCreateAttempt.Inputs(name: "Trip planning", members: ["hermes", "furina"])
        let first = build.attempt(inputs)
        XCTAssertEqual(build.attempt(inputs), first)
        let renamed = build.attempt(GroupCreateAttempt.Inputs(name: "Trips", members: ["hermes", "furina"]))
        XCTAssertNotEqual(renamed, first)
        XCTAssertEqual(build.pruned(visible: ["hermes", "furina"]).name, "  Trip planning ")
        build.clear()
        XCTAssertTrue(build.name.isEmpty)
        XCTAssertNotEqual(build.roomID, renamed)
    }

    /// A face flying into the room being started lands where the room's
    /// icon draws it: the first two side by side, three in a triangle, and
    /// a fourth or later sinking into the middle, as the icon shows three.
    func testAFaceJoiningANewRoomLandsWhereTheIconDrawsIt() {
        let rect = CGRect(x: 100, y: 200, width: 60, height: 60)
        let alone = NewRoomPortrait.slot(index: 0, count: 1, in: rect)
        XCTAssertEqual(alone.center, CGPoint(x: 130, y: 230))
        XCTAssertEqual(alone.diameter, 60, accuracy: 0.001)
        let second = NewRoomPortrait.slot(index: 1, count: 2, in: rect)
        XCTAssertEqual(second.center.x, 130 + 60 * 0.17, accuracy: 0.001)
        XCTAssertEqual(second.diameter, 60 * 0.64, accuracy: 0.001)
        let top = NewRoomPortrait.slot(index: 0, count: 3, in: rect)
        XCTAssertEqual(top.center.y, 230 - 60 * 0.22, accuracy: 0.001)
        let fourth = NewRoomPortrait.slot(index: 3, count: 4, in: rect)
        XCTAssertEqual(fourth.center, CGPoint(x: 130, y: 230))
        XCTAssertLessThan(fourth.diameter, top.diameter)
    }

    /// The room Hermes makes from a room being started stays out of the grid
    /// while the room being started stands in for it, and takes its place
    /// only once Hermes lists it; other rooms always show.
    func testAMadeRoomWaitsForItsPlaceThenTakesIt() {
        let before: Set<String> = ["trip", "dinner"]
        XCTAssertTrue(NewRoomLanding.shows("trip", before: before, starting: true))
        XCTAssertFalse(NewRoomLanding.shows("made", before: before, starting: true), "the tile stands in for it")
        XCTAssertTrue(NewRoomLanding.shows("made", before: before, starting: false), "the tile has gone")
        XCTAssertTrue(NewRoomLanding.shows("made", before: nil, starting: true), "Create wasn't tapped")
        XCTAssertEqual(NewRoomLanding.landing(made: "made", listed: ["trip", "made"]), "made")
        XCTAssertNil(NewRoomLanding.landing(made: "made", listed: ["trip", "other"]), "not listed yet: no slide")
    }

    /// A Bot Chat zooms out of its portrait only when that portrait was
    /// just tapped: the push takes the arm and keeps it while the chat is
    /// in the stack; a stale or failed tap, another bot's chat, or an open
    /// with nothing tapped (a notification, a widget) pushes as usual.
    func testOnlyATappedPortraitsChatZoomsOutOfIt() {
        let now = Date()
        var arm = BotZoomArm()
        XCTAssertNil(arm.source(open: "furina", now: now), "a notification or widget opened it")
        arm.tap("Furina", now: now)
        XCTAssertEqual(arm.source(open: "furina", now: now), "Furina", "the portrait's own id")
        // The shell pushes before the open lands, while the chat open
        // before is still the active one (build 248).
        XCTAssertEqual(arm.source(open: "atlas", now: now), "Furina", "pushed before it lands")
        XCTAssertNil(arm.source(open: "furina", now: now.addingTimeInterval(BotZoomArm.window + 1)), "stale")
        arm.pushed(open: "atlas", now: now.addingTimeInterval(0.5))
        XCTAssertEqual(arm.source(open: "atlas", now: now.addingTimeInterval(1)), "Furina", "not landed yet")
        arm.opened("furina")
        XCTAssertEqual(arm.source(open: "furina", now: now.addingTimeInterval(60)), "Furina", "Back shrinks it home")
        XCTAssertNil(arm.source(open: "atlas", now: now.addingTimeInterval(61)), "another chat opened in its place")
        arm.left()
        XCTAssertNil(arm.source(open: "furina", now: now))
        // A failed open drops only its own arm.
        arm.tap("Atlas", now: now)
        arm.openFailed("Furina")
        XCTAssertEqual(arm.source(open: "atlas", now: now), "Atlas")
        arm.openFailed("Atlas")
        XCTAssertNil(arm.source(open: "atlas", now: now))
        // Another bot's chat landing first: the push carried that one.
        arm.tap("Atlas", now: now)
        arm.pushed(open: "furina", now: now)
        arm.opened("rei")
        XCTAssertNil(arm.source(open: "rei", now: now))
        arm.left()
        // A push whose open then fails zooms no more.
        arm.tap("Atlas", now: now)
        arm.pushed(open: "furina", now: now)
        arm.openFailed("Atlas")
        XCTAssertNil(arm.source(open: "furina", now: now))
        arm.left()
        // A push with a stale arm zooms nothing, then or later.
        arm.tap("Atlas", now: now)
        arm.pushed(open: "atlas", now: now.addingTimeInterval(BotZoomArm.window + 1))
        XCTAssertNil(arm.source(open: "atlas", now: now))
    }

    /// A room's portrait arms the zoom by its own key, apart from any bot's
    /// name: its screen grows out of the room, also over a Bot Chat still
    /// named open under it, and the bot's chat after it zooms no more.
    func testARoomsPortraitZoomsItsOwnScreen() {
        let now = Date()
        let room = BotZoomArm.roomKey("trip")
        XCTAssertNotEqual(room, "trip", "never a bot's name")
        var arm = BotZoomArm()
        arm.tap(room, now: now)
        // The room shows before its push, so it has landed by then.
        arm.pushed(open: room, now: now.addingTimeInterval(0.2))
        XCTAssertEqual(arm.source(open: room, now: now.addingTimeInterval(60)), room, "Back shrinks it home")
        XCTAssertNil(arm.source(open: "furina", now: now.addingTimeInterval(60)), "the Bot Chat under it")
        arm.left()
        // A room whose open failed zooms nothing.
        arm.tap(room, now: now)
        arm.openFailed(room)
        XCTAssertNil(arm.source(open: room, now: now))
    }

    /// A ring takes the bot's glow color (picked or drawn from its photo),
    /// else its Hermes color, else its starter face's, else its name's hue
    /// (build 248); a group room's name and bubble take the same (build 254).
    @MainActor
    func testABotsRingTakesItsGlowColorFirst() {
        func bot(_ color: String?) -> BotProfile {
            BotProfile(name: "raiden", botTitle: nil, displayName: "Raiden", profileDescription: "", model: nil,
                       provider: nil, hasAvatar: true, isPinned: false, isHiddenByMeta: false,
                       appearanceColor: color, canonicalSession: nil, lastActive: nil)
        }
        let glow = ProfileGlowRGB(red: 0.5, green: 0.2, blue: 0.8)
        XCTAssertEqual(AppState.botColor(bot("#00ff00"), glow: glow), glow.color, "the glow wins")
        XCTAssertEqual(AppState.botColor(bot("#00ff00"), glow: nil), BotAvatarView.color(for: "#00ff00", name: "raiden"))
        XCTAssertEqual(AppState.botColor(bot(nil), glow: nil), BotAvatarView.color(for: nil, name: "raiden"), "the name's hue")
        var faced = bot(nil)
        faced.starterFace = 2
        XCTAssertEqual(AppState.botColor(faced, glow: nil), BotAvatarView.color(for: StarterFaces.set[2].hex, name: "raiden"),
                       "no Hermes color: its starter face's")
        // A group room names and tints the bot in the same color as its
        // ring, not its Hermes color under a picked or photo glow.
        XCTAssertEqual(
            AppState.groupMemberColor(bot: bot("#00ff00"), name: "Raiden", glows: ["raiden": glow]), glow.color
        )
        XCTAssertEqual(
            AppState.groupMemberColor(bot: bot("#00ff00"), name: "Raiden", glows: [:]),
            BotAvatarView.color(for: "#00ff00", name: "raiden")
        )
        XCTAssertEqual(
            AppState.groupMemberColor(bot: nil, name: "Guest", glows: ["raiden": glow]),
            BotAvatarView.color(for: nil, name: "Guest"), "a member with no bot: its name's hue"
        )
    }

    /// A workstream opened from its Bot Chat shows in the same pushed
    /// screen: it slides in from the trailing edge, and Main slides the Bot
    /// Chat in from the leading one. Any other change of chat just shows
    /// (Eric 2026-11-03).
    func testABotChatAndItsWorkstreamsSlideLikeAPushAndAPop() {
        typealias Shown = BotChatSwap.Shown
        let botChat = Shown(botChat: "furina", workstreamOf: nil)
        let workstream = Shown(botChat: nil, workstreamOf: "Furina")
        XCTAssertEqual(BotChatSwap.direction(from: botChat, to: workstream), .forward)
        XCTAssertEqual(BotChatSwap.direction(from: workstream, to: botChat), .back)
        XCTAssertEqual(BotChatSwap.direction(from: workstream, to: workstream), .forward, "a workstream's link to another")
        XCTAssertNil(BotChatSwap.direction(from: workstream, to: Shown(botChat: "atlas")), "another bot's chat")
        XCTAssertNil(BotChatSwap.direction(from: Shown(), to: workstream), "from a plain session")
        XCTAssertNil(BotChatSwap.direction(from: botChat, to: Shown()), "to a plain session")
        XCTAssertTrue(BotChatSwap.isBackSwipe(CGSize(width: 120, height: 30)))
        XCTAssertFalse(BotChatSwap.isBackSwipe(CGSize(width: 60, height: 0)), "too short")
        XCTAssertFalse(BotChatSwap.isBackSwipe(CGSize(width: 120, height: 100)), "mostly down")
        XCTAssertFalse(BotChatSwap.isBackSwipe(CGSize(width: -120, height: 0)), "the other way")
    }

    /// The swipe back is decided from how the drag starts and what it went
    /// through (issue 3378): a scroll that drifts sideways stays a scroll,
    /// and a selection seen at any step holds it, though the drag ends with
    /// none showing (a handle let go).
    func testTheSwipeBackIsDecidedFromTheDragsStartAndWhatItWentThrough() {
        var swipe = BackSwipeDrag()
        swipe.moved(CGSize(width: 20, height: 4), held: false)
        swipe.moved(CGSize(width: 90, height: 20), held: false)
        XCTAssertTrue(swipe.follows)
        XCTAssertEqual(swipe.shift(for: CGSize(width: 90, height: 20)), 90, "the chat follows the finger")
        XCTAssertTrue(swipe.goesBack(CGSize(width: 120, height: 30)))
        XCTAssertFalse(swipe.goesBack(CGSize(width: 60, height: 10)), "let go short of the line: it comes back")
        XCTAssertEqual(swipe.shift(for: CGSize(width: -30, height: 0)), 0, "never past its place")

        var scroll = BackSwipeDrag()
        scroll.moved(CGSize(width: 4, height: 20), held: false)
        scroll.moved(CGSize(width: 100, height: 55), held: false)
        XCTAssertFalse(scroll.follows)
        XCTAssertEqual(scroll.shift(for: CGSize(width: 100, height: 55)), 0)
        XCTAssertFalse(scroll.goesBack(CGSize(width: 100, height: 55)), "a scroll that drifted right")

        var handle = BackSwipeDrag()
        handle.moved(CGSize(width: 20, height: 0), held: true)
        handle.moved(CGSize(width: 120, height: 0), held: false)
        XCTAssertFalse(handle.goesBack(CGSize(width: 120, height: 0)), "a selection showed during the drag")

        var selectedMidway = BackSwipeDrag()
        selectedMidway.moved(CGSize(width: 20, height: 0), held: false)
        selectedMidway.moved(CGSize(width: 60, height: 0), held: true)
        XCTAssertFalse(selectedMidway.follows, "the chat stops following")
        XCTAssertFalse(selectedMidway.goesBack(CGSize(width: 120, height: 0)))

        XCTAssertTrue(BackSwipeDrag.startsSideways(CGSize(width: 20, height: 15)))
        XCTAssertFalse(BackSwipeDrag.startsSideways(CGSize(width: 14, height: 15)), "past 45°")
        XCTAssertFalse(BackSwipeDrag.startsSideways(CGSize(width: -20, height: 0)), "toward the leading edge")
        XCTAssertFalse(BackSwipeDrag().goesBack(CGSize(width: 120, height: 0)), "never moved")
    }

    /// The swipe the screen holds: a new start point is a new drag (one the
    /// system took never ended), a let-go returns the chat to its place, and
    /// a second release changes nothing.
    @MainActor
    func testTheChatsSwipeStartsAfreshAndComesBackWhenLetGo() {
        let swipe = ChatBackSwipe()
        swipe.moved(from: CGPoint(x: 100, y: 300), by: CGSize(width: 20, height: 2), held: true)
        swipe.moved(from: CGPoint(x: 100, y: 300), by: CGSize(width: 90, height: 2), held: false)
        XCTAssertEqual(swipe.shift, 0, "held at its first step")

        // Taken by the system: the next drag, from elsewhere, starts clean.
        swipe.moved(from: CGPoint(x: 140, y: 200), by: CGSize(width: 20, height: 0), held: false)
        swipe.moved(from: CGPoint(x: 140, y: 200), by: CGSize(width: 70, height: 4), held: false)
        XCTAssertEqual(swipe.shift, 70, "follows the finger")
        XCTAssertFalse(swipe.ended(from: CGPoint(x: 140, y: 200), at: CGSize(width: 70, height: 4), held: false, reduceMotion: true), "short of the line")
        XCTAssertEqual(swipe.shift, 0, "back in its place")

        swipe.moved(from: CGPoint(x: 140, y: 200), by: CGSize(width: 20, height: 0), held: false)
        XCTAssertTrue(swipe.ended(from: CGPoint(x: 140, y: 200), at: CGSize(width: 120, height: 10), held: false, reduceMotion: true))
        swipe.release(reduceMotion: true)
        XCTAssertEqual(swipe.shift, 0)
    }

    /// The slide is the transcript's own, asked for by the screen: the
    /// chat on screen leaves as Back is tapped, and the one opened comes in
    /// with its rows, whichever of the screen and the transcript hears of
    /// the open first. A swap that never draws brings the old rows back.
    @MainActor
    func testTheSwapSlidesTheTranscriptAsItsRowsAreDrawn() async throws {
        let stage = SwapStageRecorder()
        let motion = TranscriptSwapMotion()
        motion.stage = stage

        // Back: the workstream leaves at once, the Bot Chat comes in with
        // its rows.
        motion.leave(.back)
        motion.expect(.back, conversation: "opened")
        XCTAssertEqual(stage.played, ["out back at once"], "already away, it doesn't leave twice")
        XCTAssertNil(motion.rowsDrawn(conversationChanged: false, chatRows: true), "the workstream's own rows drawn again")
        XCTAssertEqual(motion.rowsDrawn(conversationChanged: true, chatRows: true), .back)
        XCTAssertNil(motion.rowsDrawn(conversationChanged: true, chatRows: true), "one slide for one swap")

        // A workstream opened: the screen hears after the rows are drawn.
        stage.reset()
        stage.shownConversation = "opened"
        stage.conversationJustChanged = true
        stage.showsChatRows = true
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, ["in forward"])
        XCTAssertNil(motion.expected)

        // The screen hears long after the rows were drawn (the open chat's
        // id follows the drawn chat's by a few hundred milliseconds):
        // nothing moves, and rows still away come back.
        stage.reset()
        stage.shownConversation = "opened"
        stage.showsChatRows = true
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, [], "rows on screen don't slide away")
        XCTAssertNil(motion.expected)
        stage.rowsAreAway = true
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, ["back"])
        // Its welcome, drawn a while ago, stays too.
        stage.reset()
        stage.shownConversation = "opened"
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, [])
        XCTAssertNil(motion.expected)
        // Drawn in this pass, the welcome steps aside for the rows.
        stage.conversationJustChanged = true
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, ["out forward"])
        XCTAssertTrue(motion.chatIsOnStage)
        // Asked again while its rows are waited for, the wait goes on.
        stage.conversationJustChanged = false
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, ["out forward"], "the welcome stays aside")
        XCTAssertEqual(motion.rowsDrawn(conversationChanged: false, chatRows: true), .forward)
        // Left while its rows were waited for, it has no slide to come
        // in with.
        stage.reset()
        stage.shownConversation = "opened"
        stage.conversationJustChanged = true
        motion.expect(.forward, conversation: "opened")
        motion.leave(.back)
        XCTAssertNil(motion.rowsDrawn(conversationChanged: false, chatRows: true))
        XCTAssertEqual(stage.played, ["out forward", "out back at once"])

        // A workstream opened, the screen hearing first: the Bot Chat
        // steps aside, never flushed from inside a view update, and the
        // workstream comes in with its rows.
        stage.reset()
        motion.expect(.forward, conversation: "opened")
        XCTAssertEqual(stage.played, ["out forward"])
        XCTAssertEqual(motion.rowsDrawn(conversationChanged: true, chatRows: true), .forward)

        // A chat with no saved rows draws its welcome first: it waits out
        // of sight, and the chat slides in when Hermes' rows land.
        stage.reset()
        motion.expect(.forward, conversation: "opened")
        XCTAssertNil(motion.rowsDrawn(conversationChanged: true, chatRows: false))
        XCTAssertTrue(motion.chatIsOnStage)
        XCTAssertEqual(motion.rowsDrawn(conversationChanged: false, chatRows: true), .forward)

        // A chat with nothing in it: its welcome comes back after a moment.
        stage.reset()
        motion.rowsPatience = .milliseconds(20)
        motion.expect(.forward, conversation: "opened")
        XCTAssertNil(motion.rowsDrawn(conversationChanged: true, chatRows: false))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.played, ["out forward", "back"])
        XCTAssertNil(motion.expected)

        // An open that fails draws nothing: the rows that left come back,
        // and the next chat drawn doesn't slide for it.
        stage.reset()
        motion.patience = .milliseconds(20)
        motion.leave(.back)
        motion.expect(.back, conversation: "opened")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stage.played, ["out back at once", "back"])
        XCTAssertNil(motion.rowsDrawn(conversationChanged: true, chatRows: true))

        // A push comes in from the trailing edge over a chat that steps
        // aside; a pop's chat leaves by that edge.
        XCTAssertEqual(TranscriptSwapSlide.arrivingShift(.forward), 1)
        XCTAssertEqual(TranscriptSwapSlide.leavingShift(.back), 1)
        XCTAssertLessThan(TranscriptSwapSlide.arrivingShift(.back), 0)
        XCTAssertLessThan(TranscriptSwapSlide.leavingShift(.forward), 0)
        // Rows that left stay away until the next slide; one coming in
        // ends where the rows are.
        let layer = CALayer()
        XCTAssertFalse(TranscriptSwapSlide.out(from: layer, by: 100).isRemovedOnCompletion)
        XCTAssertTrue(TranscriptSwapSlide.in(from: 100, opacity: 0.4).isRemovedOnCompletion)
        XCTAssertTrue(TranscriptSwapSlide.back(from: layer).isRemovedOnCompletion)
        // The screen hears of a chat twice, by the id the transcript draws
        // and then by the open chat's: one slide, asked for by the first
        // that places it.
        let botChat = BotChatSwap.Shown(botChat: "furina")
        let work = BotChatSwap.Shown(botChat: "furina", workstreamOf: "furina", workstream: "w6")
        var heard = BotChatSwap.heard(work, after: botChat, opened: false)
        XCTAssertEqual(heard.swap, .forward)
        heard = BotChatSwap.heard(work, after: heard.shown, opened: true)
        XCTAssertNil(heard.swap, "the open chat's id asks for nothing more")
        XCTAssertEqual(heard.shown, work)
        heard = BotChatSwap.heard(BotChatSwap.Shown(), after: botChat, opened: false)
        XCTAssertNil(heard.swap)
        XCTAssertEqual(heard.shown, botChat, "not placed by the drawn id, it's still the open chat's to place")
        XCTAssertEqual(BotChatSwap.heard(work, after: heard.shown, opened: true).swap, .forward)
        XCTAssertEqual(BotChatSwap.heard(BotChatSwap.Shown(), after: work, opened: true).shown, BotChatSwap.Shown(), "another kind of chat opened")
        XCTAssertEqual(BotChatSwap.heard(botChat, after: work, opened: false).swap, .back)
        var other = work
        other.workstream = "w7"
        XCTAssertEqual(BotChatSwap.heard(other, after: work, opened: false).swap, .forward, "another of the bot's workstreams")

        // The pass that changes the chat still carries the last chat's
        // rows: the new chat's are the first that differ.
        let botChatRows = [TranscriptRow(id: "m1", kind: .thinking), TranscriptRow(id: "m2", kind: .thinking)]
        var chatLeft = TranscriptRowsOfChatLeft()
        XCTAssertFalse(chatLeft.areStill(botChatRows), "no chat was left")
        chatLeft.chatChanged(showing: botChatRows)
        XCTAssertTrue(chatLeft.areStill(botChatRows))
        XCTAssertFalse(chatLeft.areStill([TranscriptRow(id: TranscriptRow.emptyID, kind: .empty)]), "the welcome is the new chat's")
        XCTAssertFalse(chatLeft.areStill(botChatRows), "rows that changed once are the new chat's from then on")
        // A Bot Chat's Load earlier isn't carried over with its messages.
        chatLeft.chatChanged(showing: [TranscriptRow(id: TranscriptRow.loadEarlierID, kind: .loadEarlier(isLoading: false))] + botChatRows)
        XCTAssertTrue(chatLeft.areStill(botChatRows))
        XCTAssertFalse(chatLeft.areStill([TranscriptRow(id: "w1", kind: .thinking)]))

        // Only a chat's own rows count as the chat having come in.
        XCTAssertFalse(TranscriptRow(id: TranscriptRow.emptyID, kind: .empty).isChatRow)
        XCTAssertFalse(TranscriptRow(id: TranscriptRow.savedCopyStatusID, kind: .savedCopyStatus(isOpening: true)).isChatRow)
        XCTAssertTrue(TranscriptRow(id: TranscriptRow.streamingID, kind: .streaming(isActive: true)).isChatRow)
    }

    /// Rows that slid away show nothing where they were, so they take no
    /// taps and VoiceOver passes them, until they slide in or come back.
    @MainActor
    func testRowsThatSlidAwayTakeNoTapsUntilTheyShowAgain() async throws {
        let suite = "swap-slide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = TranscriptViewController(
            appState: AppState(defaults: defaults, loadSavedConnection: false),
            scroller: TranscriptScroller()
        )
        // On screen, where the rows that leave slide out as a picture.
        // In the test host's scene: a window with none is never rendered,
        // and UIKit makes no picture of a view never rendered.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(100))
        let rows = controller.collectionView
        let motion = TranscriptSwapMotion()
        controller.swapMotion = motion
        XCTAssertTrue(motion.stage === controller)
        XCTAssertFalse(controller.showsChatRows, "nothing drawn yet")
        let shown = controller.view.subviews.count

        motion.leave(.back)
        XCTAssertTrue(controller.rowsAreAway)
        let picture = try XCTUnwrap(controller.leaving, "the rows that left slide out as a picture")
        XCTAssertTrue(picture.superview === controller.view)
        XCTAssertFalse(picture.isUserInteractionEnabled, "the picture of the rows that left takes no taps")
        XCTAssertTrue(picture.accessibilityElementsHidden)
        XCTAssertFalse(rows.isUserInteractionEnabled)
        XCTAssertTrue(rows.accessibilityElementsHidden)

        // The chat opened comes in.
        controller.slideIn(.back)
        XCTAssertFalse(controller.rowsAreAway)
        XCTAssertTrue(rows.isUserInteractionEnabled)
        XCTAssertFalse(rows.accessibilityElementsHidden)
        XCTAssertNil(controller.leaving)
        XCTAssertTrue(picture.superview === controller.view, "the picture finishes its slide before it goes")

        // An open that draws nothing: they come back on their own, even
        // if UIKit dropped the layer's animations meanwhile.
        motion.patience = .milliseconds(20)
        motion.leave(.back)
        let second = try XCTUnwrap(controller.leaving)
        rows.layer.removeAllAnimations()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(controller.rowsAreAway)
        XCTAssertTrue(rows.isUserInteractionEnabled)
        XCTAssertFalse(rows.accessibilityElementsHidden)
        XCTAssertNil(controller.leaving)
        XCTAssertNil(second.superview, "the picture goes as the rows come back")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(picture.superview, "the slid-in picture went after its slide")
        XCTAssertEqual(controller.view.subviews.count, shown)

        // Rows that never left aren't touched by a comeback.
        controller.comeBack()
        XCTAssertTrue(rows.isUserInteractionEnabled)
    }

    /// A quick second swap: the Bot Chat's rows drawn while the
    /// workstream's slide still waits come in from the leading edge once
    /// the screen asks, not with the workstream's slide (issue 2513).
    @MainActor
    func testASecondSwapsRowsWaitForTheirOwnSlide() {
        let stage = SwapStageRecorder()
        let motion = TranscriptSwapMotion()
        motion.stage = stage
        motion.expect(.forward, conversation: "workstream")
        XCTAssertEqual(stage.played, ["out forward"])
        XCTAssertFalse(motion.waitsForAnotherChat(than: "workstream"))
        // Back before the workstream drew: the Bot Chat's rows come first.
        stage.shownConversation = "bot-chat"
        stage.conversationJustChanged = true
        stage.showsChatRows = true
        XCTAssertTrue(motion.waitsForAnotherChat(than: "bot-chat"))
        motion.expect(.back, conversation: "bot-chat")
        XCTAssertEqual(stage.played, ["out forward", "in back"])
        XCTAssertNil(motion.expected)
        XCTAssertFalse(motion.waitsForAnotherChat(than: "bot-chat"))
    }

    /// The same with the workstream's welcome already on stage: the Bot
    /// Chat's rows still slide in with their own swap, not the wait for
    /// the workstream's.
    func testASecondSwapsRowsSlideInPastTheFirstsWelcome() {
        let stage = SwapStageRecorder()
        let motion = TranscriptSwapMotion()
        motion.stage = stage
        stage.shownConversation = "workstream"
        stage.conversationJustChanged = true
        stage.showsChatRows = false
        motion.expect(.forward, conversation: "workstream")
        XCTAssertEqual(motion.expected, .forward)
        stage.shownConversation = "bot-chat"
        stage.showsChatRows = true
        motion.expect(.back, conversation: "bot-chat")
        XCTAssertEqual(stage.played.last, "in back")
        XCTAssertNil(motion.expected)
    }

    /// A wait whose sleep ended just as a newer swap stood it down ends
    /// nothing: the newer swap keeps its slide and the rows stay away.
    @MainActor
    func testAStoodDownWaitDoesntEndTheSwapAfterIt() async throws {
        let stage = SwapStageRecorder()
        let motion = TranscriptSwapMotion()
        motion.stage = stage
        motion.patience = .milliseconds(20)
        motion.leave(.back)
        // The sleep ends while the main thread is kept, as the swap keeps
        // it; its wait is stood down before it gets to run.
        usleep(100_000)
        motion.patience = .seconds(30)
        motion.expect(.back, conversation: "opened")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(stage.played, ["out back at once"], "the old wait brought nothing back")
        XCTAssertEqual(motion.expected, .back)
        XCTAssertEqual(motion.rowsDrawn(conversationChanged: true, chatRows: true), .back)
    }

    /// A sideways scroller scrolled away from its start takes a swipe
    /// toward the trailing edge, so the swipe home waits; at its start, or
    /// one that can't scroll, leaves the swipe home as it was.
    @MainActor
    func testASidewaysScrollerThatCanScrollBackHoldsTheSwipeHome() {
        let root = UIViewController()
        let page = UIViewController()
        let navigation = UINavigationController()
        navigation.setViewControllers([root, page], animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let cards = UIScrollView(frame: CGRect(x: 0, y: 200, width: 390, height: 300))
        cards.contentSize = CGSize(width: 1000, height: 300)
        let card = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        cards.addSubview(card)
        page.view.addSubview(cards)
        let middle = CGPoint(x: 200, y: 300)

        XCTAssertFalse(SidewaysScrollTouch.canScrollBack(cards), "at its start")
        XCTAssertFalse(SidewaysScrollTouch.holdsBackSwipe(under: card, at: middle, in: window))

        cards.contentOffset = CGPoint(x: 150, y: 0)
        XCTAssertTrue(SidewaysScrollTouch.canScrollBack(cards))
        XCTAssertTrue(SidewaysScrollTouch.holdsBackSwipe(under: card, at: middle, in: window))
        XCTAssertFalse(
            SidewaysScrollTouch.holdsBackSwipe(under: card, at: CGPoint(x: 10, y: 300), in: window),
            "from the leading edge it's still the swipe back"
        )

        cards.isScrollEnabled = false
        XCTAssertFalse(SidewaysScrollTouch.canScrollBack(cards), "one that can't scroll")
        cards.isScrollEnabled = true

        let narrow = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        narrow.contentSize = CGSize(width: 390, height: 800)
        narrow.contentOffset = CGPoint(x: 0, y: 200)
        XCTAssertFalse(SidewaysScrollTouch.canScrollBack(narrow), "a scroller that only scrolls down")

        // A pager the stack sits in isn't the page's scroller.
        let pager = UIScrollView(frame: window.bounds)
        pager.contentSize = CGSize(width: 1170, height: 844)
        pager.contentOffset = CGPoint(x: 390, y: 0)
        let pagerRoot = UIViewController()
        let pagerPage = UIViewController()
        let pagerStack = UINavigationController()
        pagerStack.setViewControllers([pagerRoot, pagerPage], animated: false)
        // The page's own view straight in the pager, standing in for the
        // stack's views between them.
        pagerPage.view.frame = window.bounds
        pager.addSubview(pagerPage.view)
        XCTAssertTrue(SidewaysScrollTouch.canScrollBack(pager))
        let bubble = UIView(frame: CGRect(x: 50, y: 300, width: 200, height: 40))
        pagerPage.view.addSubview(bubble)
        XCTAssertFalse(SidewaysScrollTouch.holdsBackSwipe(under: bubble, at: middle, in: window))
        pager.removeFromSuperview()

        // The probe puts one watcher on its window, and each finger landing
        // sets what the swipe home reads: over the scrolled cards, then not.
        let probe = SidewaysScrollTouchProbe.ProbeView()
        page.view.addSubview(probe)
        page.view.addSubview(SidewaysScrollTouchProbe.ProbeView())
        XCTAssertEqual(window.gestureRecognizers?.filter { $0 is SidewaysScrollTouchRecognizer }.count, 1)
        cards.contentOffset = CGPoint(x: 150, y: 0)
        SidewaysScrollTouch.touchBegan(at: middle, in: window)
        XCTAssertTrue(SidewaysScrollTouch.lastTouchCouldScrollBack)
        SidewaysScrollTouch.touchBegan(at: CGPoint(x: 200, y: 700), in: window)
        XCTAssertFalse(SidewaysScrollTouch.lastTouchCouldScrollBack, "a finger off the cards")

        // Right to left: SwiftUI flips its scroller by a transform, so the
        // offset still counts from its leading end; a native one starts at
        // its right end, the highest offset.
        let flippedCards = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        flippedCards.contentSize = CGSize(width: 1000, height: 300)
        flippedCards.transform = CGAffineTransform(scaleX: -1, y: 1)
        XCTAssertFalse(SidewaysScrollTouch.canScrollBack(flippedCards, rightToLeft: true))
        flippedCards.contentOffset = CGPoint(x: 150, y: 0)
        XCTAssertTrue(SidewaysScrollTouch.canScrollBack(flippedCards, rightToLeft: true))
        let nativeCards = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        nativeCards.contentSize = CGSize(width: 1000, height: 300)
        nativeCards.contentOffset = CGPoint(x: 610, y: 0)
        XCTAssertFalse(SidewaysScrollTouch.canScrollBack(nativeCards, rightToLeft: true), "at its right-hand start")
        nativeCards.contentOffset = CGPoint(x: 300, y: 0)
        XCTAssertTrue(SidewaysScrollTouch.canScrollBack(nativeCards, rightToLeft: true))

        // In a right-to-left window the edge swipe starts at the right; a
        // left-to-right scroller in it still starts at its left end.
        window.semanticContentAttribute = .forceRightToLeft
        cards.semanticContentAttribute = .forceLeftToRight
        XCTAssertEqual(window.effectiveUserInterfaceLayoutDirection, .rightToLeft)
        XCTAssertTrue(SidewaysScrollTouch.holdsBackSwipe(under: card, at: middle, in: window))
        XCTAssertFalse(
            SidewaysScrollTouch.holdsBackSwipe(under: card, at: CGPoint(x: 380, y: 300), in: window),
            "from the right-hand leading edge it's the swipe back"
        )
        cards.contentOffset = .zero
        XCTAssertFalse(SidewaysScrollTouch.holdsBackSwipe(under: card, at: middle, in: window), "at its left-hand start")
        window.semanticContentAttribute = .unspecified

        // Only the first finger down sets the flag.
        let first = UITouch()
        let second = UITouch()
        XCTAssertTrue(SidewaysScrollTouchRecognizer.isFirstFinger([first], among: [first]))
        XCTAssertFalse(SidewaysScrollTouchRecognizer.isFirstFinger([second], among: [first, second]))
    }

    /// UIKit's names for the zoom's own dismissals, by which the bar
    /// keeper finds them.
    func testTheZoomsDismissalsAreKnownByName() {
        for name in ["LeadingEdgePan", "SwipeDown", "Pinch"] {
            XCTAssertTrue(SystemBackSwipes.isZoomDismissal("com.apple.UIKit.ZoomInteractiveDismiss" + name), name)
        }
        XCTAssertFalse(SystemBackSwipes.isZoomDismissal(nil))
        XCTAssertFalse(SystemBackSwipes.isZoomDismissal("UINavigationController.edgeSwipe"))
    }

    /// A bot's Bot Chat and its workstream W1, with the plugin serving
    /// workstreams.
    @MainActor
    private func appStateWithWork(policy: String = "strict") throws -> AppState {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        var response = workResponse()
        response["policy"] = policy
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina")))
        appState.botChatSessionProfiles["botchat"] = "furina"
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [BotWorkstreamsClient.capability]))
        return appState
    }

    /// Back leaves the pushed screen from a workstream as it does from the
    /// Bot Chat (Eric 2026-12-24): iOS's own Back button and swipes, all
    /// on, in both, and still on after going from one to the other.
    @MainActor
    func testAWorkstreamsScreenGoesBackAsItsBotChatsDoes() throws {
        let appState = try appStateWithWork()
        appState.activeSessionId = "botchat"
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: PushedConversationHost().environmentObject(appState))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            appState.activeSessionId = nil
        }
        func stack(in controller: UIViewController?) -> UINavigationController? {
            guard let controller else { return nil }
            return (controller as? UINavigationController)
                ?? controller.children.lazy.compactMap { stack(in: $0) }.first
        }
        func settle(_ time: TimeInterval = 5, until done: @MainActor () -> Bool) {
            let end = Date().addingTimeInterval(time)
            while !done(), Date() < end {
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func page() -> UIViewController? {
            guard let navigation = stack(in: window.rootViewController), navigation.viewControllers.count == 2,
                  navigation.transitionCoordinator == nil else { return nil }
            return navigation.topViewController
        }
        settle(until: { page() != nil })
        var botChatsSwipes: [Bool]?
        for (chat, name) in [("botchat", "the Bot Chat"), ("20261101_w1", "its workstream"), ("botchat", "the Bot Chat again")] {
            appState.activeSessionId = chat
            settle(0.5, until: { false })
            XCTAssertEqual(appState.activeWorkstream != nil, chat == "20261101_w1", name)
            let shown = try XCTUnwrap(page(), "\(name): one screen, whichever shows")
            XCTAssertFalse(shown.navigationItem.hidesBackButton, "\(name): iOS's own Back")
            let swipes = SystemBackSwipes.swipes(of: shown).map(\.isEnabled)
            XCTAssertTrue(swipes.contains(true), "\(name): iOS's own swipes")
            XCTAssertEqual(swipes, botChatsSwipes ?? swipes, "\(name): as on the Bot Chat")
            botChatsSwipes = botChatsSwipes ?? swipes
        }
    }

    /// A workstream counts as its bot's for the portrait's zoom: opened
    /// from the bot's overview it has landed by its push, so Back, which
    /// leaves from it, still shrinks it home.
    @MainActor
    func testAWorkstreamShrinksHomeIntoItsBotsPortrait() throws {
        let appState = try appStateWithWork()
        appState.activeSessionId = "botchat"
        XCTAssertEqual(appState.botZoomOpenKey, "furina")
        appState.activeSessionId = "20261101_w1"
        XCTAssertEqual(appState.botZoomOpenKey, "furina", "its workstream")
        var arm = BotZoomArm()
        arm.tap("furina")
        arm.pushed(open: appState.botZoomOpenKey)
        XCTAssertTrue(arm.landed)
        appState.activeSessionId = "20261101_plain"
        XCTAssertNil(appState.botZoomOpenKey, "an ordinary chat")
        appState.activeSessionId = nil
    }

    /// Back from a workstream leaves it the open chat under Bots Home. Its
    /// bot's portrait then opens the Bot Chat under a cover, with no slide
    /// from the workstream; Main, in the same screen, still slides.
    @MainActor
    func testABotChatOpenedFromTheListOverItsWorkstreamDoesntSlide() throws {
        let appState = try appStateWithWork()
        appState.activeSessionId = "20261101_w1"
        let botChat = BotChatSwap.Shown(botChat: "furina")
        XCTAssertEqual(appState.botChatShownAsScreenOpens.workstreamOf, "furina", "opened on the workstream")
        XCTAssertEqual(BotChatSwap.heard(botChat, after: appState.botChatShownAsScreenOpens, opened: true).swap, .back, "Main")
        appState.beginOpeningBotChat("furina", label: "Furina")
        XCTAssertEqual(appState.botChatShownAsScreenOpens, BotChatSwap.Shown())
        let heard = BotChatSwap.heard(botChat, after: appState.botChatShownAsScreenOpens, opened: true)
        XCTAssertNil(heard.swap)
        XCTAssertEqual(heard.shown, botChat, "and a workstream opened from it slides in")
        appState.endOpeningBotChat("furina")
        appState.activeSessionId = nil
    }

    /// With a bot's work turned off its Bot Chat has no bar, but a
    /// workstream's chat keeps it: beside the list on a wide window, Main
    /// is the way to the Bot Chat. The classic shell, whose bar has no All,
    /// does the same.
    @MainActor
    func testTheWorkBarStaysOverAWorkstreamWithWorkOff() throws {
        let appState = try appStateWithWork(policy: "off")
        XCTAssertEqual(appState.botWork.snapshot("furina")?.isOn, false)
        let bars: [(shell: String, all: BotWorkBarGate.All?)] = [
            ("V2", BotWorkBarGate.All(isOpen: false, opensBeside: false, toggle: {})), ("classic", nil),
        ]
        func barHeight(_ session: String?, all: BotWorkBarGate.All?) -> CGFloat {
            UIHostingController(rootView: BotWorkBarGate(
                appState: appState, work: appState.botWork, swapMotion: nil,
                place: BotWorkPlace(profile: "furina", openSession: session, farDashboardID: nil, botName: "Furina", picture: nil),
                shows: true, all: all
            ).environmentObject(appState)).sizeThatFits(in: CGSize(width: 393, height: 600)).height
        }
        for (shell, all) in bars {
            XCTAssertLessThan(barHeight(nil, all: all), 1, "\(shell): the Bot Chat")
            XCTAssertGreaterThanOrEqual(barHeight("20261101_w1", all: all), BotWorkBar.height, "\(shell): its workstream")
        }
    }

    /// A zoom dismissal let go that left the list's hidden bar over a chat
    /// brings the chat's bar back once the swipe ends; once another screen
    /// is on top, the keeper leaves the bar alone (Eric 2026-11-06: a room
    /// lost its top menus).
    @MainActor
    func testTheBarKeeperShowsTheChatsBarAgainAfterALetGoSwipeOnlyWhileItsOnTop() {
        let root = UIViewController()
        let page = UIViewController()
        let navigation = UINavigationController()
        navigation.setViewControllers([root, page], animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let swipeDown = UIPanGestureRecognizer()
        swipeDown.name = SystemBackSwipes.zoomDismissalPrefix + "SwipeDown"
        page.view.addGestureRecognizer(swipeDown)
        let keeper = NavigationBarKeeper.KeeperView()
        page.view.addSubview(keeper)
        XCTAssertTrue(keeper.page === page)
        XCTAssertTrue(keeper.watches(swipeDown), "the zoom's swipe down, by its name")

        // The swipe let go, the list's hidden bar left over the chat.
        navigation.setNavigationBarHidden(true, animated: false)
        keeper.swipeEnded()
        let shown = expectation(description: "the chat's bar is back")
        func poll(_ triesLeft: Int) {
            if !navigation.isNavigationBarHidden { return shown.fulfill() }
            guard triesLeft > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll(triesLeft - 1) }
        }
        poll(50)
        wait(for: [shown], timeout: 2)

        // iOS 27: the zoom leaves the bar faded out rather than hidden.
        navigation.navigationBar.alpha = 0
        keeper.restoreBar()
        XCTAssertEqual(navigation.navigationBar.alpha, 1)

        // Another screen on top: its bar is its own.
        navigation.pushViewController(UIViewController(), animated: false)
        navigation.setNavigationBarHidden(true, animated: false)
        navigation.navigationBar.alpha = 0
        keeper.restoreBar()
        XCTAssertTrue(navigation.isNavigationBarHidden, "another screen's bar is its own")
        XCTAssertEqual(navigation.navigationBar.alpha, 0)
        keeper.removeFromSuperview()
    }

    /// A zoom's dismissal takes the page out of its stack while it runs, so
    /// the page has no stack when the finger lifts; the keeper still finds
    /// it, waits for the page to be put back and shows its faded bar again
    /// (iOS 27.2 simulator: the bar stayed at alpha 0 after every let-go
    /// swipe until the keeper kept the stack).
    @MainActor
    func testTheBarKeeperWaitsForAPageTheZoomTookOutOfTheStack() {
        let root = UIViewController()
        let page = UIViewController()
        let navigation = UINavigationController()
        navigation.setViewControllers([root, page], animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let keeper = NavigationBarKeeper.KeeperView()
        page.view.addSubview(keeper)

        // The finger lifts while the page is out of the stack.
        navigation.setViewControllers([root], animated: false)
        XCTAssertNil(page.navigationController)
        navigation.navigationBar.alpha = 0
        keeper.swipeEnded()
        // The let-go dismissal puts it back, its bar still faded out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            navigation.setViewControllers([root, page], animated: false)
            navigation.navigationBar.alpha = 0
        }
        let shown = expectation(description: "the chat's bar is back")
        func poll(_ triesLeft: Int) {
            if navigation.topViewController === page, navigation.navigationBar.alpha == 1 { return shown.fulfill() }
            guard triesLeft > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll(triesLeft - 1) }
        }
        poll(75)
        wait(for: [shown], timeout: 3)
        keeper.removeFromSuperview()
    }

    /// A Duo's side strip draws a chat's Back and ⋯ outside the bar's views
    /// and keeps them gone after a zoom swipe let go even with the bar back
    /// at full alpha (issue 3590, a Duo simulator on build 298): after such a
    /// swipe the keeper hides the bar and shows it again once, and answers
    /// neither its own hide nor a resize landing meanwhile with more. A
    /// return to the app takes no such step.
    @MainActor
    func testTheBarKeeperHidesAndShowsTheBarOnceAfterAZoomSwipeForTheSideStrip() {
        let root = UIViewController()
        let page = UIViewController()
        let navigation = UINavigationController()
        navigation.setViewControllers([root, page], animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let keeper = NavigationBarKeeper.KeeperView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        page.view.addSubview(keeper)
        keeper.layoutIfNeeded()
        XCTAssertTrue(keeper.page === page)
        defer { keeper.removeFromSuperview() }
        // Hold the bar long enough that a stalled main queue can't close the
        // window between observing the hide and asserting it.
        let defaultHold = NavigationBarKeeper.KeeperView.nudgeHold
        NavigationBarKeeper.KeeperView.nudgeHold = 1
        defer { NavigationBarKeeper.KeeperView.nudgeHold = defaultHold }

        func pause(_ seconds: TimeInterval) {
            let done = expectation(description: "pause \(seconds)")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
            self.wait(for: [done], timeout: seconds + 3)
        }

        // A return to the app with the bar faded: shown again, no nudge.
        navigation.navigationBar.alpha = 0
        keeper.restoreBar(.cameBack)
        XCTAssertEqual(navigation.navigationBar.alpha, 1)
        pause(1)
        XCTAssertEqual(keeper.nudgeCount, 0)

        // A zoom swipe let go with the bar faded: the nudge, once.
        navigation.navigationBar.alpha = 0
        keeper.restoreBar(.swipe)
        XCTAssertEqual(navigation.navigationBar.alpha, 1)
        let nudged = expectation(description: "the keeper hid the bar")
        func poll(_ triesLeft: Int) {
            if keeper.nudgeCount == 1 { return nudged.fulfill() }
            guard triesLeft > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { poll(triesLeft - 1) }
        }
        poll(300)
        wait(for: [nudged], timeout: 4)
        // A resize meanwhile, and a look of its own: both wait it out.
        keeper.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        keeper.layoutIfNeeded()
        keeper.restoreBar(.swipe)
        XCTAssertTrue(navigation.isNavigationBarHidden, "its own hide is left alone, not answered")
        pause(1.5)
        XCTAssertFalse(navigation.isNavigationBarHidden, "the bar is shown again")
        XCTAssertEqual(navigation.navigationBar.alpha, 1)
        XCTAssertEqual(keeper.nudgeCount, 1, "once, not again for its own hide")
    }

    /// A chat's bar left hidden or faded while the app was away comes back
    /// once the app is in front again, and after the page changes size; a
    /// bar whose own view was left hidden comes back too (issue 3590: on a
    /// Duo unfolded in landscape the list toggle, Back and ⋯ were gone
    /// after a trip to another app until the view changed).
    @MainActor
    func testTheBarKeeperShowsTheBarAgainOnComingBackAndAfterAResize() {
        let root = UIViewController()
        let page = UIViewController()
        let navigation = UINavigationController()
        navigation.setViewControllers([root, page], animated: false)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let keeper = NavigationBarKeeper.KeeperView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        page.view.addSubview(keeper)
        keeper.layoutIfNeeded()
        XCTAssertTrue(keeper.page === page)

        func waitForTheBar(_ what: String) {
            let shown = expectation(description: what)
            func poll(_ triesLeft: Int) {
                let bar = navigation.navigationBar
                if !navigation.isNavigationBarHidden, !bar.isHidden, bar.alpha == 1 { return shown.fulfill() }
                guard triesLeft > 0 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll(triesLeft - 1) }
            }
            poll(100)
            wait(for: [shown], timeout: 3)
        }

        // Back from another app with the bar faded out.
        navigation.navigationBar.alpha = 0
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        waitForTheBar("the bar is back on coming back")

        // Unfolded or turned: the page lays out at a new size.
        navigation.setNavigationBarHidden(true, animated: false)
        keeper.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        keeper.layoutIfNeeded()
        waitForTheBar("the bar is back after a resize")

        // The bar's own view left hidden while the stack says it shows.
        navigation.navigationBar.isHidden = true
        keeper.restoreBar(.cameBack)
        XCTAssertFalse(navigation.navigationBar.isHidden)

        // Another screen on top: its bar is its own, whatever the return.
        navigation.pushViewController(UIViewController(), animated: false)
        navigation.navigationBar.alpha = 0
        keeper.restoreBar(.cameBack)
        XCTAssertEqual(navigation.navigationBar.alpha, 0)
        keeper.removeFromSuperview()
    }

    /// Bots Home's voice button lists the shown bots to call, the one that
    /// talked last first, ties in roster order (Eric 2026-11-03).
    func testBotsHomesVoiceButtonListsTheBotUsedLastFirst() {
        func bot(_ name: String, _ lastActive: Double?, hidden: Bool = false) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: false, isHiddenByMeta: hidden,
                       appearanceColor: nil, canonicalSession: nil, lastActive: lastActive)
        }
        let roster = [bot("atlas", 10), bot("rei", nil), bot("furina", 30), bot("kai", 50, hidden: true), bot("nia", nil)]
        XCTAssertEqual(V2VoiceButton.botsToCall(roster).map(\.name), ["furina", "atlas", "rei", "nia"])
        // A tap reads the bot from the roster as it is then: its row now,
        // and none once the bot has gone, so the list can say so.
        let choice = V2VoiceBotChoice(id: "furina", label: "Furina")
        XCTAssertEqual(V2VoiceButton.bot(choice, in: [bot("atlas", 10), bot("furina", 70)])?.lastActive, 70)
        XCTAssertNil(V2VoiceButton.bot(choice, in: [bot("atlas", 10)]))
    }

    /// Bots Home's Group Chats probe and the roster ask again on their own
    /// after a failure, four times at most, so their notice clears once
    /// Hermes answers (Eric 2026-11-04).
    @MainActor
    func testANoticesReadAsksAgainFourTimesThenStops() async {
        XCTAssertEqual((0..<5).map(TransientReadRetry.delay(after:)), [2, 4, 8, 16, nil])
        var retry = TransientReadRetry()
        for _ in 0..<6 { retry.schedule {} }
        XCTAssertEqual(retry.attempts, 4, "no fifth try")
        retry.succeeded()
        XCTAssertEqual(retry.attempts, 0, "an answer starts the delays again")
    }

    /// A dragged portrait carries a marked name, so text dragged in from
    /// another app is never taken for a bot.
    func testABotDragCarriesAMarkedName() {
        XCTAssertEqual(BotDragPayload.botName(from: BotDragPayload.payload(for: "furina")), "furina")
        XCTAssertNil(BotDragPayload.botName(from: "furina"))
        XCTAssertNil(BotDragPayload.botName(from: BotDragPayload.prefix))
    }

    /// A room's tile carries its marked id, which no bot portrait takes for
    /// a bot, nor a room's tile a bot's for a room.
    func testARoomDragCarriesAMarkedIDThatNoBotTakes() {
        let payload = RoomDragPayload.payload(for: "room-1")
        XCTAssertEqual(RoomDragPayload.roomID(from: payload), "room-1")
        XCTAssertNil(BotDragPayload.botName(from: payload))
        XCTAssertNil(RoomDragPayload.roomID(from: BotDragPayload.payload(for: "furina")))
        XCTAssertNil(RoomDragPayload.roomID(from: RoomDragPayload.prefix))
    }

    /// The group chats keep the person's order by room id, saved apart from
    /// the bots' and synced as `groups.order`; a room it doesn't name yet
    /// (one just made) comes first, where Hermes lists it, and ids match
    /// exactly.
    @MainActor
    func testTheGroupChatsOrderIsSavedAndSyncedApartFromTheBots() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let slot = appState.groupRoomOrderSlot
        XCTAssertEqual(slot.key, "groups.order")
        XCTAssertNil(slot.read())
        appState.moveGroupRoom("b", before: "a", shown: ["a", "b", "c"])
        XCTAssertEqual(slot.read() as? [String], ["b", "a", "c"])
        let key = BotOrder.roomStorageKey(scope: appState.dashboardListsScope)
        XCTAssertEqual(defaults.stringArray(forKey: key), ["b", "a", "c"])
        XCTAssertTrue(appState.botOrder.isEmpty, "the bots' order is its own")
        appState.moveGroupRooms(fromOffsets: IndexSet(integer: 2), toOffset: 0, shown: ["b", "a", "c"])
        XCTAssertEqual(appState.groupRoomOrder.names, ["c", "b", "a"])
        XCTAssertEqual(appState.groupRoomOrder.arrange(["a", "new", "b", "c"], name: { $0 }), ["new", "c", "b", "a"])
        // A drag after a room was made keeps it where it shows.
        appState.moveGroupRoom("a", before: "c", shown: ["new", "c", "b", "a"])
        XCTAssertEqual(appState.groupRoomOrder.names, ["new", "a", "c", "b"])
        // Room ids are case-sensitive: "A" is another room.
        XCTAssertEqual(BotOrder(names: ["a", "A"], kind: .rooms).names, ["a", "A"])
        XCTAssertEqual(BotOrder(names: ["a", "A"]).names, ["a"], "bots match in any case")
        slot.write(nil)
        XCTAssertTrue(appState.groupRoomOrder.isEmpty)
        XCTAssertNil(defaults.stringArray(forKey: key))
    }

    /// A room's tile dropped on another takes its place: carried on, it goes
    /// after the one it lands on (two rooms swap); carried back, before it.
    /// The room in hand clears with its drag.
    @MainActor
    func testARoomDroppedOnAnotherTakesItsPlace() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let rooms = ["a", "b", "c", "d"]
        func drop(_ moved: String, onto target: String?) {
            appState.dropGroupRoom(moved, onto: target, shown: appState.groupRoomOrder.arrange(rooms, name: { $0 }))
        }
        drop("a", onto: "b")
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "a", "c", "d"], "onto its right neighbour: they swap")
        drop("b", onto: "a")
        XCTAssertEqual(appState.groupRoomOrder.names, ["a", "b", "c", "d"])
        drop("a", onto: "c")
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "c", "a", "d"])
        drop("d", onto: "b")
        XCTAssertEqual(appState.groupRoomOrder.names, ["d", "b", "c", "a"])
        drop("d", onto: nil)
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "c", "a", "d"])
        drop("a", onto: "a")
        XCTAssertEqual(appState.groupRoomOrder.names, ["b", "c", "a", "d"])

        RoomDragPayload.lifted = nil
        XCTAssertNil(RoomDragPayload.lifted)
        autoreleasepool {
            let provider = RoomDragPayload.lift("r")
            XCTAssertEqual(RoomDragPayload.lifted, "r")
            XCTAssertTrue(RoomDragPayload.isLive)
            withExtendedLifetime(provider) {}
        }
        // The system may let go of the item mid-drag: the room stays in
        // hand a while, so the drag keeps showing a move, not a +.
        XCTAssertEqual(RoomDragPayload.lifted, "r")
        // ...but a drop reads its own text then, so a foreign one never
        // borrows the room.
        XCTAssertFalse(RoomDragPayload.isLive)
        XCTAssertNil(RoomDragPayload.lifted(at: Date().addingTimeInterval(BotDragPayload.liftedGrace + 1)),
                     "a drag that's gone leaves no room in hand")
        // Seen 2 s on, it's still in hand a second past its first expiry.
        let roomLifted = Date()
        RoomDragPayload.seen(at: roomLifted.addingTimeInterval(2))
        XCTAssertEqual(RoomDragPayload.lifted(at: roomLifted.addingTimeInterval(BotDragPayload.liftedGrace + 1)), "r")
        RoomDragPayload.lifted = nil
        autoreleasepool {
            let provider = BotDragPayload.lift("Ayaka")
            withExtendedLifetime(provider) {}
        }
        XCTAssertEqual(BotDragPayload.lifted, "Ayaka")
        XCTAssertFalse(BotDragPayload.isLive)
        XCTAssertNil(BotDragPayload.lifted(at: Date().addingTimeInterval(BotDragPayload.liftedGrace + 1)))
        // A drop target seeing it in hand keeps it there past the grace.
        let botLifted = Date()
        BotDragPayload.seen(at: botLifted.addingTimeInterval(2))
        XCTAssertEqual(BotDragPayload.lifted(at: botLifted.addingTimeInterval(BotDragPayload.liftedGrace + 1)), "Ayaka")
        BotDragPayload.lifted = nil
    }

    /// A bot dropped on another takes its place, as a room does (bots match
    /// in any case), and a merge needs the bot held still over the face or
    /// just above or beside it: carried across it, or in the gap to the next
    /// cell or on its name, the drop only moves.
    @MainActor
    func testABotDroppedOnAnotherTakesItsPlaceAndMergesOnlyHeldStill() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.dropBot("Ayaka", onto: "furina", shown: ["ayaka", "Furina", "Yelan"])
        XCTAssertEqual(appState.botOrder.names, ["Furina", "Ayaka", "Yelan"], "onto its right neighbour: they swap")
        XCTAssertLessThan(BotDragPayload.slideDwell, BotDragPayload.mergeDwell, "a bot slides into place before it could swell for a room")
        // Pinned bots show first: carried on, a bot goes after its target in
        // the order itself, so two pinned neighbours still swap.
        let pinnedFirst = BotOrder(names: ["Tighnari", "Ayaka", "Bennett"], kind: .bots)
            .dropping("Ayaka", onto: "Bennett", shown: ["Ayaka", "Bennett", "Tighnari"])
        XCTAssertEqual(pinnedFirst.names, ["Tighnari", "Bennett", "Ayaka"])
        appState.dropBot("Yelan", onto: "Furina", shown: ["Furina", "Ayaka", "Yelan"])
        XCTAssertEqual(appState.botOrder.names, ["Yelan", "Furina", "Ayaka"])

        let face = CGRect(x: 10, y: 0, width: 80, height: 80)
        let zone = BotDragPayload.mergeZone(face: face)
        XCTAssertTrue(zone.contains(CGPoint(x: 50, y: 40)))
        XCTAssertTrue(zone.contains(CGPoint(x: 12, y: 40)), "the face's rim starts a room")
        XCTAssertTrue(zone.contains(CGPoint(x: 0, y: 40)), "so does a hold just beside it")
        XCTAssertTrue(zone.contains(CGPoint(x: 50, y: -10)), "or just above it")
        XCTAssertFalse(zone.contains(CGPoint(x: -10, y: 40)), "the gap to the next cell moves")
        XCTAssertFalse(zone.contains(CGPoint(x: 50, y: 85)), "the name under it moves")

        // A drop's location reads in the cell's space whichever space it
        // comes in.
        let cell = CGRect(x: 200, y: 300, width: 110, height: 150)
        var seen = false
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 50, y: 40), cellInWindow: cell, windowSpace: &seen), CGPoint(x: 50, y: 40))
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 250, y: 340), cellInWindow: cell, windowSpace: &seen), CGPoint(x: 50, y: 40))
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 50, y: 40), cellInWindow: .zero, windowSpace: &seen), CGPoint(x: 50, y: 40))

        // A first-row cell near the window's corner: a window point over its
        // face also fits the cell's own bounds. Taken as documented until a
        // point outside them shows the window's space, then read that way.
        let corner = CGRect(x: 16, y: 125, width: 110, height: 160)
        var windowSpace = false
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 60, y: 140), cellInWindow: corner, windowSpace: &windowSpace), CGPoint(x: 60, y: 140))
        XCTAssertFalse(windowSpace)
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 60, y: 200), cellInWindow: corner, windowSpace: &windowSpace), CGPoint(x: 44, y: 75))
        XCTAssertTrue(windowSpace)
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 60, y: 140), cellInWindow: corner, windowSpace: &windowSpace), CGPoint(x: 44, y: 15))
        // A point outside the cell's window frame is left alone.
        XCTAssertEqual(BotDragPayload.cellPoint(CGPoint(x: 5, y: 5), cellInWindow: corner, windowSpace: &windowSpace), CGPoint(x: 5, y: 5))
        XCTAssertTrue(BotDragPayload.staysStill(CGPoint(x: 55, y: 45), from: CGPoint(x: 50, y: 40)))
        XCTAssertFalse(BotDragPayload.staysStill(CGPoint(x: 70, y: 40), from: CGPoint(x: 50, y: 40)))
    }

    /// Group Settings from a room's tile shows once that room is open and
    /// its settings are read, and not for another room or long after.
    func testGroupSettingsFromATileWaitsForItsRoomBriefly() {
        let now = Date()
        let request = GroupSettingsRequest(roomID: "r", at: now)
        XCTAssertTrue(request.shows(openRoomID: "r", canEdit: true, now: now.addingTimeInterval(2)))
        XCTAssertFalse(request.shows(openRoomID: "r", canEdit: false, now: now), "settings not read yet")
        XCTAssertFalse(request.shows(openRoomID: "other", canEdit: true, now: now))
        XCTAssertFalse(request.shows(openRoomID: "r", canEdit: true,
                                     now: now.addingTimeInterval(GroupSettingsRequest.lifetime + 1)))
    }

    /// A drop ends the hover before it lands, so a face that was swollen a
    /// moment before still starts a room (Eric 2026-11-04: it never did).
    func testADropJustAfterTheFaceSwelledStillStartsARoom() {
        let now = Date()
        XCTAssertTrue(BotDragPayload.dropMerges(mergeReady: true, endedAt: nil, now: now))
        XCTAssertTrue(BotDragPayload.dropMerges(mergeReady: false, endedAt: now.addingTimeInterval(-0.2), now: now))
        XCTAssertFalse(BotDragPayload.dropMerges(mergeReady: false, endedAt: now.addingTimeInterval(-2), now: now),
                       "a hover that ended a while ago moves")
        XCTAssertFalse(BotDragPayload.dropMerges(mergeReady: false, endedAt: nil, now: now), "never swollen: moves")
        // After a slide into its place, a drop only acts to start a room.
        XCTAssertFalse(BotDragPayload.dropActs(placed: true, merges: false), "slid here: a plain drop doesn't move it back")
        XCTAssertTrue(BotDragPayload.dropActs(placed: true, merges: true), "slid here, then held still: the room starts")
        XCTAssertTrue(BotDragPayload.dropActs(placed: false, merges: false))
    }

    /// Pinned bots come first, each group in the person's order, so Pin
    /// does something once the bots have been dragged into an order
    /// (Eric 2026-11-04).
    @MainActor
    func testPinnedBotsComeFirstInThePersonsOrder() throws {
        func bot(_ name: String, pinned: Bool = false) -> BotProfile {
            BotProfile(name: name, botTitle: nil, displayName: name, profileDescription: "", model: nil,
                       provider: nil, hasAvatar: false, isPinned: pinned, isHiddenByMeta: false,
                       appearanceColor: nil, canonicalSession: nil, lastActive: nil)
        }
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.setBotOrder(BotOrder(names: ["atlas", "furina", "nahida", "raiden"]))
        let roster = [bot("raiden", pinned: true), bot("nahida"), bot("furina", pinned: true), bot("atlas")]
        XCTAssertEqual(appState.orderedBots(roster).map(\.name), ["furina", "raiden", "atlas", "nahida"])
    }

    /// Bots is the launch tab: a plain session opened over it still lands
    /// in Sessions, and only a bot's own chats stay in Bots.
    func testAPlainSessionOpenedOverBotsLandsInSessions() {
        XCTAssertEqual(V2Tab.conversationTab(selected: .bots, isBotsChat: false), .chats)
        XCTAssertEqual(V2Tab.conversationTab(selected: .bots, isBotsChat: true), .bots)
        XCTAssertEqual(V2Tab.conversationTab(selected: .chats, isBotsChat: true), .chats)
        XCTAssertEqual(V2Tab.conversationTab(selected: .tasks, isBotsChat: false), .chats)
        // From Pulse or Artifacts pushed in Bots: Back goes to that page.
        XCTAssertEqual(V2Tab.conversationTab(selected: .bots, isBotsChat: false, fromBotsPage: true), .bots)
        XCTAssertEqual(V2Tab.conversationTab(selected: .chats, isBotsChat: false, fromBotsPage: true), .chats)
    }

    /// A Bot Chat opened from a list of bots (a portrait, the overview's
    /// Chat, a row) says so before the list closes: the shell routes the
    /// chat then, before it lands, whatever chat was open before.
    @MainActor
    func testABotChatOpeningFromBotsSaysSoUntilItsOpenEnds() throws {
        let suite = "BotWorkstreamsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.showSidebar = true
        appState.beginOpeningBotChat("chef")
        XCTAssertEqual(appState.botChatOpening, "chef")
        XCTAssertFalse(appState.showSidebar)
        // A newer open of another bot keeps its own mark.
        appState.beginOpeningBotChat("coach")
        appState.endOpeningBotChat("chef")
        XCTAssertEqual(appState.botChatOpening, "coach")
        appState.endOpeningBotChat("coach")
        XCTAssertNil(appState.botChatOpening)

        // The shell places the coming Bot Chat in Bots (nothing was open
        // before), and once placed, a plain session goes to Sessions.
        XCTAssertFalse(appState.placesConversationAsBotChat)
        appState.beginOpeningBotChat("chef")
        XCTAssertTrue(appState.placesConversationAsBotChat)
        XCTAssertEqual(V2Tab.conversationTab(selected: .bots, isBotsChat: appState.placesConversationAsBotChat), .bots)
        appState.botChatOpeningPlaced()
        XCTAssertFalse(appState.placesConversationAsBotChat)
        appState.endOpeningBotChat("chef")
        XCTAssertNil(appState.botChatOpening)

        // So does a room Bots Home opens, with no Bot Chat under it.
        let room = BotZoomArm.roomKey("trip")
        appState.beginOpeningBotChat(room)
        XCTAssertEqual(V2Tab.conversationTab(selected: .bots, isBotsChat: appState.placesConversationAsBotChat), .bots)
        appState.botChatOpeningPlaced()
        appState.endOpeningBotChat(room)
        XCTAssertNil(appState.botChatOpening)
    }

    /// A portrait's status: what needs the user first, then what's
    /// working, else nothing, and nothing while work is off.
    func testThePortraitPillSaysWhatNeedsYouFirst() throws {
        let both = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertEqual(BotPortraitStatus.of(both), .needsYou(1))
        var working = workResponse()
        working["counts"] = ["working": 2, "needs_you": 0, "ready": 0]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: working, profile: "furina")), .working(2))
        var quiet = workResponse()
        quiet["counts"] = ["working": 0, "needs_you": 0, "ready": 1]
        // Nothing going on but its unanswered ask of Nahida.
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: quiet, profile: "furina")), .waitingOn("Nahida"))
        quiet["work"] = [] as [[String: Any]]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: quiet, profile: "furina")), .idle)
        var off = workResponse()
        off["policy"] = "off"
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: off, profile: "furina")), .idle)
        XCTAssertEqual(BotPortraitStatus.of(nil), .idle)
        // Talking in a room: after its own work, before waiting on a bot,
        // and without the plugin's workstreams too.
        XCTAssertEqual(BotPortraitStatus.of(nil, talkingIn: ["Trip"]), .inRooms(["Trip"]))
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: working, profile: "furina"), talkingIn: ["Trip"]),
                       .working(2))
        quiet["work"] = workResponse()["work"]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: quiet, profile: "furina"), talkingIn: ["Trip", "Ops"]),
                       .inRooms(["Trip", "Ops"]))
        XCTAssertEqual(BotPortraitStatus.idle.title, "")
    }

    /// A running chat's step, as the plugin notes it (GET /live-steps),
    /// says what the bot is doing in place of "Replying" (Eric 2026-11-26),
    /// in the Lock Screen's words: the newest step among the chats the
    /// registry says run, never a step of a chat it doesn't.
    func testThePortraitSaysTheStepARunningChatIsOn() throws {
        let listed: [String: Any] = ["ok": true, "steps": [
            "rt-1": ["phase": "tool", "tool": "terminal", "since": 10.0],
            "st-2": ["phase": "thinking", "tool": NSNull(), "since": 12.0],
            "rt-3": ["phase": "tool", "tool": "something_new", "since": 50.0],
            "bad": ["phase": "shouting"],
        ]]
        let steps = try XCTUnwrap(BotLiveStep.steps(listed: listed))
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(steps["rt-1"], BotLiveStep(phase: .tool, tool: .terminal, since: 10))
        XCTAssertEqual(steps["rt-3"]?.tool, .tool, "A category this app doesn't know is just a tool")
        XCTAssertNil(steps["st-2"]?.tool)
        XCTAssertNil(BotLiveStep.steps(listed: ["detail": "Not Found"]))

        XCTAssertEqual(BotLiveStep.newest(in: steps, chats: [["rt-1"], ["st-2", "rt-2"]]), steps["st-2"])
        XCTAssertEqual(BotLiveStep.newest(in: steps, chats: [["rt-1"]]), steps["rt-1"])
        XCTAssertNil(BotLiveStep.newest(in: steps, chats: [["gone"]]))

        XCTAssertEqual(steps["rt-1"]?.titleKey, "Running a command")
        XCTAssertEqual(steps["st-2"]?.titleKey, "Thinking")
        XCTAssertEqual(BotLiveStep(phase: .approval, tool: nil, since: 0).titleKey, "Waiting for your approval")
        XCTAssertEqual(BotLiveStep(phase: .input, tool: nil, since: 0).titleKey, "Waiting for your answer")

        let step = steps["rt-1"]
        XCTAssertEqual(BotPortraitStatus.of(nil, chats: BotLiveChats(working: 1, waiting: 0, step: step)), .replying(step))
        XCTAssertEqual(BotPortraitStatus.replying(step).title, step?.title)
        XCTAssertEqual(BotPortraitStatus.replying(nil).title, AppLocalization.string("Replying", table: .bots))

        var index = SessionLiveStatusIndex()
        XCTAssertEqual(index.workingChats(), [])
        index = SessionLiveStatusIndex(rows: [
            LiveSessionStatus(runtimeSessionId: "rt-1", storedSessionId: "st-1", status: "working"),
            LiveSessionStatus(runtimeSessionId: "rt-9", storedSessionId: "", status: "waiting"),
        ])
        XCTAssertEqual(index.workingChats(), [["rt-1", "st-1"]])
        XCTAssertEqual(index.workingChats(leavingOut: ["st-1"]), [])

        // A Bot Overview reads its one bot: the others keep their steps, a
        // failed read keeps the bot's last ones, and an idle bot's go.
        let ada = ["rt-1": BotLiveStep(phase: .tool, tool: .terminal, since: 1)]
        let bea = ["rt-5": BotLiveStep(phase: .thinking, tool: nil, since: 2)]
        let newer = ["rt-1": BotLiveStep(phase: .thinking, tool: nil, since: 3)]
        let current = ["ada": ada, "bea": bea]
        XCTAssertEqual(AppState.mergedLiveSteps(current, read: ["ada": newer], idle: []), ["ada": newer, "bea": bea])
        XCTAssertEqual(AppState.mergedLiveSteps(current, read: [:], idle: []), current)
        XCTAssertEqual(AppState.mergedLiveSteps(current, read: [:], idle: ["bea"]), ["ada": ada])
    }

    /// Live status for every bot: what the bot's chats do (its profile's
    /// registry and the plugin's waits) shows on its portrait, without the
    /// plugin's workstreams too. A chat waiting on the user needs them,
    /// a running chat says it's replying, never working (its workstreams
    /// only, Eric 2026-11-16), and a room it talks in comes first
    /// when nothing else works, since a room's turns run in its chats.
    func testThePortraitSaysWhatTheBotsChatsDo() throws {
        XCTAssertEqual(BotPortraitStatus.of(nil, chats: BotLiveChats(working: 2, waiting: 0)), .replying(nil))
        XCTAssertEqual(BotPortraitStatus.of(nil, chats: BotLiveChats(working: 2, waiting: 1)), .needsYou(1))
        XCTAssertEqual(BotPortraitStatus.of(nil, talkingIn: ["Trip"], chats: BotLiveChats(working: 1, waiting: 0)),
                       .inRooms(["Trip"]))
        XCTAssertEqual(BotPortraitStatus.of(nil, chats: BotLiveChats()), .idle)
        let both = try XCTUnwrap(BotWorkSnapshot(response: workResponse(), profile: "furina"))
        XCTAssertEqual(BotPortraitStatus.of(both, chats: BotLiveChats(working: 0, waiting: 2)), .needsYou(3),
                       "Its workstreams' and its chats' waits add up")
        var working = workResponse()
        working["counts"] = ["working": 2, "needs_you": 0, "ready": 0]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: working, profile: "furina"),
                                            chats: BotLiveChats(working: 1, waiting: 0)), .working(2),
                       "its chats replying aren't workstreams")
        var quiet = workResponse()
        quiet["counts"] = ["working": 0, "needs_you": 0, "ready": 1]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: quiet, profile: "furina"),
                                            chats: BotLiveChats(working: 1, waiting: 0)), .replying(nil),
                       "A running chat says more than an unanswered ask")
        var off = workResponse()
        off["policy"] = "off"
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: off, profile: "furina"),
                                            chats: BotLiveChats(working: 0, waiting: 1)), .needsYou(1))

        // A registry counts as one bot's only when Hermes' session authority
        // listed it (its rows name their source), leaving out the bot's
        // workstreams, which their own list counts.
        let scoped = SessionLiveStatusIndex(rows: [
            LiveSessionStatus(runtimeSessionId: "rt-chat", storedSessionId: "chat", status: "working", isProfileScoped: true),
            LiveSessionStatus(runtimeSessionId: "rt-work", storedSessionId: "work", status: "working", isProfileScoped: true),
            LiveSessionStatus(runtimeSessionId: "rt-ask", storedSessionId: "ask", status: "waiting", isProfileScoped: true),
            LiveSessionStatus(runtimeSessionId: "rt-idle", storedSessionId: "idle", status: "idle", isProfileScoped: true),
        ])
        XCTAssertEqual(scoped.counts(leavingOut: ["work"]), BotLiveChats(working: 1, waiting: 1))
        let legacy = SessionLiveStatusIndex(rows: [
            LiveSessionStatus(runtimeSessionId: "rt-chat", storedSessionId: "chat", status: "working"),
        ])
        XCTAssertNil(legacy.counts(), "The legacy dashboard lists every profile's chats under each")
        let chat = SessionSummary(id: "chat", alternateIds: [], title: "Chat", model: "Hermes", updatedLabel: "",
                                  profile: "default", source: .chat, isActive: false, isArchived: false)
        XCTAssertEqual(legacy.status(for: chat), .working, "Its rows still light chat rows by id")
        let row = LiveSessionStatus(from: ["id": .string("rt"), "session_key": .string("s"), "status": .string("working"), "source": .null])
        XCTAssertEqual(row?.isProfileScoped, true)
        XCTAssertEqual(LiveSessionStatus(from: ["id": .string("rt")])?.isProfileScoped, false)
    }

    /// Hand-offs between bots: answering another bot's ask comes before its
    /// own work, and an unanswered ask of its own shows when nothing else
    /// does; a closed or answered one shows nothing.
    func testThePortraitSaysWhoItHelpsAndWhoItWaitsOn() throws {
        var response = workResponse()
        response["counts"] = ["working": 1, "needs_you": 0, "ready": 0, "waiting": 1]
        var rows = response["work"] as? [[String: Any]] ?? []
        rows.append(["ref": "A2", "kind": "ask_in", "status": "running", "title": "Trip", "bot": "Hermes"])
        response["work"] = rows
        let helping = BotPortraitStatus.of(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(helping, .helping("Hermes"))
        XCTAssertTrue(helping.title.contains("Hermes"), helping.title)
        // No ask in and no work of its own: waiting on Nahida (A1).
        rows = rows.filter { $0["ref"] as? String != "A2" }
        rows.append(["ref": "A3", "kind": "ask_in", "status": "done", "title": "Old", "bot": "Hermes"])
        response["work"] = rows
        response["counts"] = ["working": 0, "needs_you": 0, "ready": 0, "waiting": 1]
        let waiting = BotPortraitStatus.of(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(waiting, .waitingOn("Nahida"))
        XCTAssertEqual(waiting.otherBot, "Nahida")
        // Its own work comes before waiting.
        response["counts"] = ["working": 2, "needs_you": 0, "ready": 0, "waiting": 1]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: response, profile: "furina")), .working(2))
    }

    /// Background agents the Bot Chat itself started show on its portrait,
    /// with its workstreams off too, where it's the one delegating; its
    /// workstreams' work comes first (app issue 2206).
    func testThePortraitShowsTheBotChatsOwnAgents() throws {
        var off = workResponse()
        off["policy"] = "off"
        off["bot_chat_agents"] = 2
        let delegating = BotPortraitStatus.of(BotWorkSnapshot(response: off, profile: "furina"))
        XCTAssertEqual(delegating, .agents(2))
        XCTAssertFalse(delegating.title.isEmpty)
        off["bot_chat_agents"] = 0
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: off, profile: "furina")), .idle)
        off.removeValue(forKey: "bot_chat_agents")
        XCTAssertEqual(BotWorkSnapshot(response: off, profile: "furina")?.botChatAgentCount, 0, "an older plugin")

        var on = workResponse()
        on["bot_chat_agents"] = 1
        on["counts"] = ["working": 2, "needs_you": 0, "ready": 0]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: on, profile: "furina")), .working(2))
        on["counts"] = ["working": 0, "needs_you": 0, "ready": 0]
        on["work"] = [] as [[String: Any]]
        XCTAssertEqual(BotPortraitStatus.of(BotWorkSnapshot(response: on, profile: "furina"), talkingIn: ["Trip"]),
                       .agents(1), "before talking in a room")
    }
}

/// Bot Screen: the host's screen status and lease as Hermes gives them, who
/// drives the bot's screen as the plugin keeps it, and the keys the type bar
/// sends.
extension BotModeTests {
    private func screenStatus(_ fields: [String: Any]) throws -> BotScreenStatus {
        let object = try XCTUnwrap(AnyCodable(jsonObject: fields).objectValue)
        return try XCTUnwrap(BotScreenStatus(object))
    }

    func testBotScreenStatusReadsHermesFields() throws {
        let status = try screenStatus([
            "supported": true, "installed": false, "missing": ["xvfb", "xfce4"], "running": false,
            "geometry": "1280x800", "install_command": "sudo apt-get install -y xvfb xfce4",
            "profile": "furina", "profile_key": "abc",
            "lease": ["holder": "human", "viewer_hash": "0123456789ab", "epoch": 3],
            "image_switch": ["current_image": "python:3.12", "target_image": "hermes-desktop"],
        ])
        XCTAssertTrue(status.isSupported)
        XCTAssertFalse(status.isInstalled)
        XCTAssertEqual(status.missing, ["xvfb", "xfce4"])
        XCTAssertEqual(status.installCommand, "sudo apt-get install -y xvfb xfce4")
        XCTAssertEqual(status.aspectRatio, 1.6, accuracy: 0.001)
        XCTAssertEqual(status.imageSwitch, .init(current: "python:3.12", target: "hermes-desktop"))
        XCTAssertTrue(status.lease.isHuman)
        XCTAssertEqual(status.lease.epoch, 3)
        XCTAssertTrue(status.lease.isHeld(byViewerHash: "0123456789ab"))
        XCTAssertFalse(status.lease.isHeld(byViewerHash: "ffffffffffff"))
        XCTAssertFalse(status.lease.isHeld(byViewerHash: nil))
        // No "supported" field: not a status at all.
        XCTAssertNil(BotScreenStatus(try XCTUnwrap(AnyCodable(jsonObject: ["running": true]).objectValue)))
    }

    func testBotScreenLeaseDefaultsToTheBot() throws {
        let status = try screenStatus(["supported": false, "geometry": "wide"])
        XCTAssertFalse(status.isSupported)
        XCTAssertFalse(status.lease.isHuman)
        XCTAssertEqual(status.aspectRatio, 1.6, accuracy: 0.001)
    }

    func testBotScreenViewerHashMatchesHermes() {
        // hashlib.sha256(b"viewer-1").hexdigest()[:12]
        XCTAssertEqual(BotScreenLease.hash(ofViewer: "viewer-1"), "63a9e8a8c2d8")
    }

    func testBotScreenUseKeepsNowApartFromLast() throws {
        let use = try XCTUnwrap(BotScreenUse([
            "controlling": NSNull(),
            "last": ["session_id": "w1", "kind": "workstream", "ref": "W1", "title": "Login bug", "at": 1_800_000_000.0],
            "waiting": [["session_id": "w2", "ref": "W2"], ["session_id": "chat"]],
        ]))
        XCTAssertNil(use.controlling)
        XCTAssertEqual(use.last?.ref, "W1")
        XCTAssertEqual(use.last?.at, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(use.waitingRefs, ["W2"])
        XCTAssertEqual(BotScreenUse.name(of: try XCTUnwrap(use.last)), "W1")
        XCTAssertNil(BotScreenUse(nil))
    }

    /// Opened from a chat's menu (issue 2132), the sheet names that chat as
    /// "this chat" whatever its kind; any other chat keeps its own name.
    func testBotScreenUseNamesTheOpenChat() throws {
        let use = try XCTUnwrap(BotScreenUse([
            "controlling": ["session_id": "s1", "kind": "chat", "title": "Trip plans"],
            "last": ["session_id": "w1", "kind": "workstream", "ref": "W1"],
        ]))
        let controlling = try XCTUnwrap(use.controlling)
        XCTAssertTrue(controlling.isChat(in: ["s1", "durable-1"]))
        XCTAssertFalse(controlling.isChat(in: []))
        XCTAssertEqual(BotScreenUse.name(of: controlling), "Trip plans")
        XCTAssertEqual(BotScreenUse.name(of: controlling, openChat: ["s1"]), AppLocalization.string("this chat", table: .bots))
        XCTAssertEqual(BotScreenUse.name(of: try XCTUnwrap(use.last), openChat: ["s1"]), "W1")
        XCTAssertEqual(BotScreenUse.controllingLine(controlling, openChat: ["s1"]),
                       AppLocalization.string("This chat is using the screen", table: .bots))
        XCTAssertEqual(BotScreenUse.controllingLine(controlling),
                       AppLocalization.string("\("Trip plans") is using the screen", table: .bots))
    }

    /// Which bot's screen a chat's menu opens (issue 2132): a Bot Chat's or
    /// workstream's bot, an ordinary chat's profile, never a room or a saved copy.
    func testBotScreenMenuProfile() {
        func profile(inRoom: Bool = false, botChat: String? = nil, workstream: String? = nil, savedCopy: Bool = false,
                     session: String? = "s1", row: String? = nil) -> String? {
            BotScreenUse.menuProfile(inRoom: inRoom, botChatProfile: botChat, workstreamProfile: workstream,
                                     savedCopy: savedCopy, sessionID: session, rowProfile: row, activeProfile: "work")
        }
        XCTAssertEqual(profile(botChat: "furina"), "furina")
        XCTAssertEqual(profile(workstream: "furina"), "furina")
        XCTAssertEqual(profile(row: "furina"), "furina")
        XCTAssertEqual(profile(row: ""), "work")
        XCTAssertEqual(profile(), "work")
        XCTAssertNil(profile(inRoom: true, botChat: "furina"))
        XCTAssertNil(profile(inRoom: true))
        XCTAssertNil(profile(savedCopy: true))
        XCTAssertNil(profile(session: nil))
        XCTAssertNil(profile(session: ""))
    }

    func testBotScreenKeysyms() {
        XCTAssertEqual(BotScreenKey.keysym(for: "a"), 0x61)
        XCTAssertEqual(BotScreenKey.keysym(for: "é"), 0xE9)
        XCTAssertEqual(BotScreenKey.keysym(for: "€"), 0x0100_20AC)
        XCTAssertEqual(BotScreenKey.keysym(for: "\n"), 0xFF0D)
        XCTAssertEqual(BotScreenKey.escape.keysym, 0xFF1B)
    }

    func testWorkRowReadsItsScreenAndAScreenAskNeedsYou() throws {
        let response: [String: Any] = [
            "ok": true, "policy": "strict", "bot": "Furina",
            "counts": ["working": 0, "needs_you": 1, "ready": 0],
            "screen": ["controlling": ["session_id": "w2", "kind": "workstream", "ref": "W2", "since": 1_800_000_000.0]],
            "work": [
                ["ref": "W1", "kind": "workstream", "status": "ready", "title": "Sign in", "session_id": "w1",
                 "screen": "", "screen_used_at": 1_800_000_000.0, "screen_ask": "Sign in to GitHub",
                 "actions": ["send"]],
                ["ref": "W2", "kind": "workstream", "status": "running", "title": "Book", "session_id": "w2",
                 "screen": "controlling", "screen_used_at": 1_800_000_100.0, "actions": ["send", "stop"]],
            ],
        ]
        let snapshot = try XCTUnwrap(BotWorkSnapshot(response: response, profile: "furina"))
        XCTAssertEqual(snapshot.screen?.controlling?.ref, "W2")
        let asking = snapshot.items[0]
        XCTAssertEqual(asking.screenAsk, "Sign in to GitHub")
        XCTAssertTrue(asking.needsYou)
        XCTAssertEqual(asking.screen, "")
        XCTAssertNotNil(asking.screenUsedAt)
        XCTAssertEqual(snapshot.items[1].screen, "controlling")
        XCTAssertFalse(snapshot.items[1].needsYou)
        // Told to carry on: its ask goes, and so does its "needs you".
        var row: [String: Any] = try XCTUnwrap((response["work"] as? [[String: Any]])?.first)
        row["status"] = "running"
        row["screen_ask"] = ""
        let moved = snapshot.replacing(try XCTUnwrap(BotWorkItem(row: row)))
        XCTAssertEqual(moved.needsYouCount, 0)
        XCTAssertEqual(moved.workingCount, 1)
        // A done row still asking stays in Active, where its count points.
        var done = try XCTUnwrap((response["work"] as? [[String: Any]])?.first)
        done["status"] = "done"
        let doneAsking = try XCTUnwrap(BotWorkItem(row: done))
        XCTAssertTrue(doneAsking.isActive)
        XCTAssertTrue(doneAsking.needsYou)
    }

    @MainActor
    func testSendCallRequestToWorkstreamExitsPromptlyOnCancellation() async throws {
        let suite = "BotWorkstreamsCancelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        // Mark bot work as currently reading and recently pre-read so the 5s wait loop runs.
        _ = appState.botWork.beginReading("default")
        appState.botWork.callPreReads["default"] = Date()
        let thread = VoiceThreadTarget(runtimeSessionID: "ws-cancel-1", storedSessionID: nil, title: "Work", profile: "default")

        let sendTask = Task {
            await appState.sendCallRequestToWorkstream(thread, "status update")
        }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        sendTask.cancel()
        let result = await sendTask.value
        let elapsed = ContinuousClock.now - start

        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, .seconds(2), "cancelled sendCallRequestToWorkstream must not spin for 5s")
        appState.botWork.endReading("default")
    }

    @MainActor
    func testAnswerWorkstreamApprovalSkipsRefusalAndRefreshAfterDashboardSwitch() async throws {
        let suite = "BotWorkstreamsApprovalSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashA = SavedDashboard(id: UUID(), label: "A", normalizedURL: "https://a.example.test")
        let dashB = SavedDashboard(id: UUID(), label: "B", normalizedURL: "https://b.example.test")
        let appState = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashA.id, dashboards: [dashA, dashB])
        )
        let transport = WorkstreamHangingTransport()
        let connection = HermesConnection(baseUrl: dashA.normalizedURL, ticket: "t")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport },
            keepaliveInterval: nil,
            monitorsPath: false
        )
        try await client.connect()
        defer { client.disconnect() }
        appState.client = client
        appState.isConnected = true
        appState.activeSessionId = "s-work"

        let approval = ApprovalActivity(
            sessionId: "s-work",
            requestId: "req-42",
            command: "rm -rf /tmp/x",
            description: "Clean temp",
            choices: ["once", "deny"],
            allowPermanent: false,
            smartDenied: false,
            status: .pending,
            choice: nil,
            error: nil
        )
        appState.messages = [
            ChatMessage(id: "msg-approval", role: .assistant, content: "", timestamp: "1", approval: approval)
        ]
        let item = try XCTUnwrap(BotWorkItem(row: ["ref": "W1", "kind": "workstream", "status": "waiting"]))
        let workApproval = BotWorkItem.Approval(requestID: "req-42", command: "rm -rf /tmp/x", description: "Clean temp")

        let answerTask = Task {
            await appState.answerWorkstreamApproval(workApproval, item: item, profile: "default", approve: true)
        }
        for _ in 0..<50 where transport.sentCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Dashboard switches while approval.respond is in flight.
        appState.savedDashboardRegistry.activeDashboardID = dashB.id
        appState.botWork.clear()
        transport.failSocket()

        let took = await answerTask.value
        XCTAssertFalse(took)
        XCTAssertNil(appState.botWork.refusal("default", ref: "W1"), "stale approval failure must not set refusal on new dashboard")
        XCTAssertFalse(appState.botWork.isActing("W1", profile: "default"))
    }

    func testBotScreenStreamBufferCapsPendingBytesAndPumpStopsCleanlyOnOverflow() async {
        let buffer = BotScreenStreamBuffer(pieceBytes: 64, maxPendingBytes: 128)
        XCTAssertTrue(buffer.append(Data(repeating: 0x41, count: 64)))
        XCTAssertTrue(buffer.append(Data(repeating: 0x42, count: 64)))
        // Exceeding 128 bytes fails cleanly and drops buffered bytes rather than growing unboundedly.
        XCTAssertFalse(buffer.append(Data(repeating: 0x43, count: 1)))
        XCTAssertTrue(buffer.drain().isEmpty)

        // Pump exits cleanly when a single oversized frame overflows the buffer.
        let pumpBuffer = BotScreenStreamBuffer(pieceBytes: 32, maxPendingBytes: 64)
        let delivered = LockedCounter()
        await BotScreenStreamPump.run(
            receive: { .data(Data(repeating: 0x55, count: 65)) },
            buffer: pumpBuffer,
            deliver: { pieces in delivered.add(pieces.count) }
        )
        XCTAssertEqual(delivered.value, 0, "overflow frame must stop the pump cleanly")
    }

    @MainActor
    func testBotScreenSupportCancelsTasksOnResetAndDeinit() async throws {
        let transport = WorkstreamHangingTransport()
        let connection = HermesConnection(baseUrl: "https://screen.example.test", ticket: "t")
        let client = HermesClient(
            connection: connection,
            profile: "default",
            transportFactory: { transport },
            keepaliveInterval: nil,
            monitorsPath: false
        )
        try await client.connect()
        defer { client.disconnect() }

        var support: BotScreenSupport? = BotScreenSupport()
        support?.check("default", client: client)
        for _ in 0..<50 where transport.sentCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.sentCount, 1)

        // Reset cancels in-flight probe without crashing or marking supported.
        support?.reset()
        XCTAssertFalse(support?.isSupported("default") ?? true)

        // Deinit cancels any remaining probe/retry tasks cleanly while a probe is in flight.
        weak var weakSupport = support
        support?.check("default", client: client)
        for _ in 0..<50 where transport.sentCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.sentCount, 2, "replacement probe must be in flight before releasing support")
        support = nil
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(weakSupport, "BotScreenSupport must not leak via strong Task self captures")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
    func add(_ delta: Int) {
        lock.lock(); count += delta; lock.unlock()
    }
}

private final class WorkstreamHangingTransport: HermesWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sentCount = 0
    private var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    var sentCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _sentCount
    }

    func makeSocket(
        request: URLRequest,
        onOpen: @escaping (any HermesWebSocket) -> Void,
        onCloseBeforeOpen: @escaping (any HermesWebSocket) -> Void
    ) -> any HermesWebSocket {
        WorkstreamHangingSocket(
            onResume: { sock in onOpen(sock) },
            onSend: { [weak self] in
                self?.lock.lock()
                self?._sentCount += 1
                self?.lock.unlock()
            },
            onReceive: { [weak self] cont in
                self?.lock.lock()
                self?.receiveContinuation = cont
                self?.lock.unlock()
            }
        )
    }

    func failSocket() {
        lock.lock()
        let cont = receiveContinuation
        receiveContinuation = nil
        lock.unlock()
        cont?.resume(throwing: URLError(.networkConnectionLost))
    }

    func invalidate() { failSocket() }
    func handshakeStatus(for socket: any HermesWebSocket) -> Int? { nil }
    func refusedRedirectTarget(for socket: any HermesWebSocket) -> URL? { nil }
}

private final class WorkstreamHangingSocket: HermesWebSocket {
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private let onResume: (WorkstreamHangingSocket) -> Void
    private let onSend: () -> Void
    private let onReceive: (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void

    init(
        onResume: @escaping (WorkstreamHangingSocket) -> Void,
        onSend: @escaping () -> Void,
        onReceive: @escaping (CheckedContinuation<URLSessionWebSocketTask.Message, Error>) -> Void
    ) {
        self.onResume = onResume
        self.onSend = onSend
        self.onReceive = onReceive
    }

    func resume() { onResume(self) }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { self.closeCode = closeCode }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { onReceive($0) }
    }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        onSend()
        completionHandler(nil)
    }
}

/// A transcript that only notes what `TranscriptSwapMotion` asks of it.
@MainActor
private final class SwapStageRecorder: TranscriptSwapStage {
    var shownConversation: String? = "left"
    var conversationJustChanged = false
    var showsChatRows = false
    var rowsAreAway = false
    var played: [String] = []

    func slideOut(_ swap: BotChatSwap, atOnce: Bool) {
        rowsAreAway = true
        played.append("out \(swap)" + (atOnce ? " at once" : ""))
    }

    func slideIn(_ swap: BotChatSwap) {
        rowsAreAway = false
        played.append("in \(swap)")
    }

    func comeBack() {
        guard rowsAreAway else { return }
        rowsAreAway = false
        played.append("back")
    }

    func reset() {
        shownConversation = "left"
        conversationJustChanged = false
        showsChatRows = false
        rowsAreAway = false
        played = []
    }
}

/// Whether someone is typing, as the chat screen tells the bar.
private final class WorkBarTyping: ObservableObject {
    @Published var isTyping = false
}

/// The conversation screen pushed over a list, as a tab's stack has it.
private struct PushedConversationHost: View {
    @State private var path = [0]

    var body: some View {
        NavigationStack(path: $path) {
            Color.clear.navigationDestination(for: Int.self) { _ in V2ConversationScreen() }
        }
    }
}

/// The bar over a bot's composer alone, at the foot of a phone's width.
private struct WorkBarHost: View {
    @ObservedObject var typing: WorkBarTyping
    let appState: AppState
    let place: BotWorkPlace

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            BotWorkBarGate(
                appState: appState, work: appState.botWork, swapMotion: nil, place: place, shows: !typing.isTyping,
                all: BotWorkBarGate.All(isOpen: false, opensBeside: false, toggle: {})
            )
            .equatable()
        }
        .environmentObject(appState)
    }
}
