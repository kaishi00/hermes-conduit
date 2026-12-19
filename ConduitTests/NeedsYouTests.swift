//
//  NeedsYouTests.swift
//  ConduitTests
//
//  Hermes is waiting on you (issue 1705): the plugin's list of waiting
//  chats as the store reads it, and when it shows a banner. An extension of
//  ChatOnScreenTests (main actor, the same pushes' neighbour), so the test
//  plan gains no class.
//

import XCTest
@testable import Conduit

extension ChatOnScreenTests {
    private func needsYouWait(_ id: String, _ session: String, at: Double, kind: String = "approval") -> [String: Any] {
        ["id": id, "kind": kind, "session_ids": [session, "rt-\(session)"], "title": "Chat \(session)",
         "summary": "Run the migration?", "questions": kind == "question" ? 2 : 0, "at": at]
    }

    /// A Duo's status strip, in a pushed chat, counts the waits in other
    /// chats: the open chat's card is on screen, and with no strip there's
    /// no button to count for (issue 3593).
    func testADuosStripCountsOtherChatsWaitsOnly() throws {
        let open = try XCTUnwrap(NeedsYouItem(host: needsYouWait("a1", "s1", at: 1), profile: "atlas"))
        let other = try XCTUnwrap(NeedsYouItem(host: needsYouWait("a2", "s2", at: 2, kind: "question"), profile: "atlas"))
        let isOpen: (NeedsYouItem) -> Bool = { $0.id == open.id }
        XCTAssertEqual(StripNeedsYou.count(slot: true, waits: [open, other], isOpen: isOpen), 1)
        XCTAssertEqual(StripNeedsYou.count(slot: true, waits: [open], isOpen: isOpen), 0, "only the open chat's wait: no button")
        XCTAssertEqual(StripNeedsYou.count(slot: false, waits: [open, other], isOpen: isOpen), 0, "no strip: no button")
    }

    func testNeedsYouReadsThePluginsWaitsAndSkipsOnesNamingNoChat() throws {
        let item = try XCTUnwrap(NeedsYouItem(host: needsYouWait("a1", "s1", at: 1_800_000_000), profile: "atlas"))
        XCTAssertEqual(item.kind, .approval)
        XCTAssertEqual(item.sessionIDs, ["s1", "rt-s1"])
        XCTAssertEqual(item.title, "Chat s1")
        XCTAssertEqual(item.since, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(item.id, "atlas\u{1F}a1", "two profiles' ids never collide")
        let question = try XCTUnwrap(NeedsYouItem(host: needsYouWait("q1", "s2", at: 1, kind: "question"), profile: "atlas"))
        XCTAssertEqual(question.questions, 2)
        XCTAssertNil(NeedsYouItem(host: ["id": "x", "kind": "approval", "session_ids": [" "]], profile: "atlas"))
        XCTAssertNil(NeedsYouItem(host: ["id": "x", "kind": "other", "session_ids": ["s"]], profile: "atlas"))
    }

    /// A bot's portrait counts its workstreams that wait on the user, and
    /// Needs you lists the same ones (notifier 0.230.0, Eric 2026-12-04):
    /// a workstream's approval names its work, and one cut off or asking
    /// for the screen is a row of its own, with no card to scroll to.
    func testNeedsYouListsTheWorkstreamsAPortraitCounts() throws {
        var approval = needsYouWait("a1", "w-1", at: 3)
        approval["work"] = "W1"
        let asks = try XCTUnwrap(NeedsYouItem(host: approval, profile: "atlas"))
        XCTAssertEqual(asks.kind, .approval)
        XCTAssertEqual(asks.work, "W1")
        XCTAssertNil(asks.workWait)
        XCTAssertTrue(asks.revealsCard, "its chat's card holds it")
        let cut: [String: Any] = ["id": "work-W2", "kind": "workstream", "reason": "interrupted", "work": "W2",
                                  "session_ids": ["w-2"], "title": "Tidy the docs", "summary": "Hermes restarted",
                                  "questions": 0, "at": 2]
        let row = try XCTUnwrap(NeedsYouItem(host: cut, profile: "atlas"))
        XCTAssertEqual(row.kind, .workstream)
        XCTAssertEqual(row.workWait, .interrupted)
        XCTAssertEqual(row.sessionIDs, ["w-2"])
        XCTAssertEqual(row.summaryLine, "Hermes restarted")
        XCTAssertFalse(row.revealsCard, "its bar shows it, there's no card to scroll to")
        XCTAssertEqual(row.kindLine, AppLocalization.string("Cut off before it finished"))
        var screen = cut
        screen["reason"] = "screen"
        let looks = try XCTUnwrap(NeedsYouItem(host: screen, profile: "atlas"))
        XCTAssertEqual(looks.workWait, .screen)
        XCTAssertEqual(looks.kindLine, AppLocalization.string("Needs you on its screen"))
        var waits = cut
        waits["reason"] = "needs_you"
        XCTAssertEqual(try XCTUnwrap(NeedsYouItem(host: waits, profile: "atlas")).kindLine, AppLocalization.string("Needs you"))
        // A reason a newer plugin names still lists the row, as the portrait counts it; one naming no work isn't one.
        var unknown = cut
        unknown["reason"] = "later"
        let later = try XCTUnwrap(NeedsYouItem(host: unknown, profile: "atlas"))
        XCTAssertNil(later.workWait)
        XCTAssertEqual(later.kindLine, AppLocalization.string("Needs you"))
        var unnamed = cut
        unnamed.removeValue(forKey: "work")
        XCTAssertNil(NeedsYouItem(host: unnamed, profile: "atlas"))
    }

    /// Issue 2683: a card drawn from its row answers through the gateway
    /// the list named, else the profile's pairing key, else the gateway the
    /// host reported; and its answer is then sealed, never plaintext.
    func testANeedsYouCardAnswersThroughItsProfilesGatewaySealed() throws {
        let dashboard = UUID()
        func key(_ gateway: String, profile: String?, installation: String = "inst", dashboardID: UUID? = nil,
                 at: TimeInterval = 1, retired: Bool = false) -> E2EKeyRecord {
            var record = E2EKeyRecord(kid: "kid-\(gateway)", secret: Data(repeating: 7, count: 32), installationID: installation,
                                      gatewayID: gateway, dashboardID: (dashboardID ?? dashboard).uuidString, profile: profile,
                                      createdAt: Date(timeIntervalSince1970: at))
            if retired { record = record.retired(at: Date()) }
            return record
        }
        func resolve(listed: String? = nil, records: [E2EKeyRecord], reported: String? = nil) -> String? {
            AppState.needsYouCardGatewayID(listed: listed, dashboardID: dashboard, profile: "Atlas",
                                           installationID: "inst", records: records, reported: reported)
        }
        let records = [
            key("gw-old", profile: "atlas", at: 1),
            key("gw-atlas", profile: "atlas", at: 2),
            key("gw-retired", profile: "atlas", at: 3, retired: true),
            key("gw-other-phone", profile: "atlas", installation: "other", at: 4),
            key("gw-other-dashboard", profile: "atlas", dashboardID: UUID(), at: 5),
            key("gw-default", profile: "default", at: 6),
        ]
        XCTAssertEqual(resolve(listed: "gw-listed", records: records, reported: "gw-reported"), "gw-listed")
        XCTAssertEqual(resolve(records: records, reported: "gw-reported"), "gw-atlas", "the profile's newest current key")
        XCTAssertEqual(resolve(records: [key("gw-default", profile: "default")], reported: "gw-reported"), "gw-reported")
        XCTAssertNil(resolve(records: []))

        let body = PushNotificationService.respondBody(requestID: "conduit-push-abc123def456", answer: "staging",
                                                       relayGatewayID: resolve(records: records))
        let sealed = try PushNotificationService.sealedRespondBody(body, requestID: "conduit-push-abc123def456",
                                                                   installationID: "inst", records: records)
        XCTAssertNotEqual(sealed["answer"], "staging", "an encrypted pairing never gets the answer in plaintext")
        XCTAssertEqual(sealed["gateway_id"], "gw-atlas")

        // Issue 2692: a listed gateway with no key here, while the profile
        // has one under another, must be sealed or refused (Eric).
        func mustSeal(_ gateway: String, _ records: [E2EKeyRecord]) -> Bool {
            AppState.needsYouCardMustSeal(gatewayID: gateway, dashboardID: dashboard, profile: "Atlas",
                                          installationID: "inst", records: records)
        }
        XCTAssertTrue(mustSeal("gw-listed", records), "re-paired: a key for the profile under another gateway")
        XCTAssertFalse(mustSeal("gw-atlas", records), "its own key seals it")
        XCTAssertFalse(mustSeal("gw-listed", [key("gw-default", profile: "default")]), "another profile's key says nothing")
        XCTAssertFalse(mustSeal("gw-listed", [key("gw-atlas", profile: "atlas", retired: true)]), "nor a retired one")
        XCTAssertFalse(mustSeal("gw-listed", []), "a plaintext pairing answers as before")

        // Worked out at the send, from the keys as they are then.
        let context = PushNotificationService.RowCardSealContext(gatewayID: "gw-listed", dashboardID: dashboard, profile: "Atlas")
        let plain = ["answer": "staging", "gateway_id": "gw-listed"]
        func refused(_ context: PushNotificationService.RowCardSealContext?, _ records: [E2EKeyRecord]?) -> Bool {
            PushNotificationService.rowCardAnswerRefused(context: context, body: plain, installationID: "inst", records: records)
        }
        XCTAssertTrue(refused(context, records), "no key for the listed gateway, one for the profile elsewhere")
        XCTAssertTrue(refused(context, nil), "keys that can't be read refuse")
        XCTAssertFalse(refused(context, []), "a plaintext pairing sends")
        XCTAssertFalse(refused(nil, records), "a card with no context (a push's) sends as before")
        // A restored card whose pairing got its key after the draw: no
        // route was kept, so the body names no gateway; still refused.
        let keyed = PushNotificationService.RowCardSealContext(gatewayID: "gw-atlas", dashboardID: dashboard, profile: "Atlas")
        XCTAssertTrue(PushNotificationService.rowCardAnswerRefused(context: keyed, body: ["answer": "staging"],
                                                                   installationID: "inst", records: records),
                      "an encrypted pairing's answer never goes unsealed")
    }

    /// Questions that don't pause the turn (notifier 0.189.0+): an open
    /// one is a row that opens the chat that asked, carrying its choices;
    /// one naming no chat, or already answered, isn't listed.
    func testAQuestionThatWaitsPastItsTurnIsARowWithItsChoices() throws {
        let questions: [[String: Any]] = [
            ["id": "P7", "kind": "proposal", "ref": "", "at": 1_800_000_100.0, "text": "Roll back the deploy?",
             "status": "open", "answer": "", "why": [], "actions": ["answer"], "choices": ["Roll back", "Wait"],
             "recommended": "Roll back", "going_ahead": true, "chat": "c1", "session_ids": ["c1"],
             "chat_title": "Deploy watch"],
            ["id": "P8", "kind": "proposal", "ref": "", "at": 1_800_000_200.0, "text": "Stop W1?", "status": "open",
             "answer": "", "why": [], "actions": ["approve", "decline"], "chat": "", "session_ids": []],
            ["id": "P9", "kind": "proposal", "ref": "", "at": 1_800_000_300.0, "text": "Done?", "status": "approved",
             "answer": "", "why": [], "actions": [], "chat": "c2", "session_ids": ["c2"]],
            // A kept clarify answered in words since: its answer action no longer makes it wait.
            ["id": "P10", "kind": "proposal", "ref": "", "at": 1_800_000_400.0, "text": "What note?", "status": "answered",
             "answer": "Ship it", "why": [], "actions": ["answer"], "chat": "c3", "session_ids": ["c3"], "source": "clarify"],
        ]
        let items = try XCTUnwrap(NeedsYouItem.items(listed: ["waiting": [], "questions": questions], profile: "atlas"))
        XCTAssertEqual(items.map(\.waitID), ["asked-P7"])
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.sessionIDs, ["c1"])
        XCTAssertEqual(item.title, "Deploy watch")
        XCTAssertEqual(item.kind, .question)
        XCTAssertEqual(item.asked?.choices, ["Roll back", "Wait"])
        XCTAssertEqual(item.asked?.recommended, "Roll back")
        XCTAssertTrue(item.asked?.canAnswer == true)
        XCTAssertEqual(item.kindLine, "Going ahead with “Roll back” unless you pick another")
        XCTAssertNil(item.card, "no relay card: it's answered in its chat or on the Work panel")
    }

    /// Issue 4965: an open question whose only answer is the user's own
    /// words (plugin 0.306.0+ lists `words`, with no `answer` to tap) is a
    /// row as the Work panel lists it; answered, or naming no chat, it isn't.
    func testAQuestionAnsweredOnlyInWordsIsARow() throws {
        let questions: [[String: Any]] = [
            ["id": "P11", "kind": "proposal", "ref": "", "at": 1_800_000_100.0, "text": "Which branch?",
             "status": "open", "answer": "", "why": [], "actions": ["words", "dismiss"], "chat": "c1",
             "session_ids": ["c1"], "chat_title": "Release"],
            ["id": "P12", "kind": "proposal", "ref": "", "at": 1_800_000_200.0, "text": "Which tag?",
             "status": "answered", "answer": "v2", "why": [], "actions": ["words"], "chat": "c2", "session_ids": ["c2"]],
            ["id": "P13", "kind": "proposal", "ref": "", "at": 1_800_000_300.0, "text": "Which repo?",
             "status": "open", "answer": "", "why": [], "actions": ["words"], "chat": "", "session_ids": []],
        ]
        let items = try XCTUnwrap(NeedsYouItem.items(listed: ["waiting": [], "questions": questions], profile: "atlas"))
        XCTAssertEqual(items.map(\.waitID), ["asked-P11"])
        XCTAssertTrue(items.first?.asked?.canAnswerInOwnWords == true)
        XCTAssertFalse(items.first?.asked?.canAnswer == true)
        XCTAssertTrue(items.first?.asked?.answersInWords == true, "no Approve or Decline, and never told as a yes or no")
    }

    /// Issue 2683: the list's gateway reaches every row, an empty one none.
    func testTheWaitingListsGatewayReachesItsRows() throws {
        let rows = [needsYouWait("q1", "s1", at: 1, kind: "question"), needsYouWait("a1", "s2", at: 2)]
        let items = try XCTUnwrap(NeedsYouItem.items(listed: ["waiting": rows, "gateway_id": " gw-1 "], profile: "atlas"))
        XCTAssertEqual(items.map(\.relayGatewayID), ["gw-1", "gw-1"])
        let older = try XCTUnwrap(NeedsYouItem.items(listed: ["waiting": rows], profile: "atlas"))
        XCTAssertEqual(older.map(\.relayGatewayID), [nil, nil], "an older plugin names none")
        XCTAssertEqual(NeedsYouItem.items(listed: ["waiting": rows, "gateway_id": "  "], profile: "atlas")?.map(\.relayGatewayID), [nil, nil])
        XCTAssertNil(NeedsYouItem.items(listed: ["error": "boom"], profile: "atlas"), "an error body is a failed read")
        // Issue 2758: a profile that notifies several devices names each one's gateway.
        let several: [String: Any] = ["waiting": rows, "gateway_id": "gw-1",
                                      "gateways": ["11111111-1111-4111-8111-111111111111": "gw-1", "22222222-2222-4222-8222-222222222222": "gw-2"]]
        XCTAssertEqual(NeedsYouItem.items(listed: several, profile: "atlas",
                                          installationID: "22222222-2222-4222-8222-222222222222")?.map(\.relayGatewayID), ["gw-2", "gw-2"])
        XCTAssertEqual(NeedsYouItem.items(listed: several, profile: "atlas",
                                          installationID: "33333333-3333-4333-8333-333333333333")?.map(\.relayGatewayID), ["gw-1", "gw-1"],
                       "a device the profile doesn't list falls back to the main pairing's")
    }

    /// Issue 2683: a row-drawn card's gateway outlives a relaunch only for
    /// a pairing this iPhone holds a current key for, and then answers
    /// sealed from the kept copy.
    func testARowDrawnCardsGatewayIsKeptAcrossRelaunchOnlyWhenEncrypted() {
        let current = E2EKeyRecord(kid: "k1", secret: Data(repeating: 3, count: 32), installationID: "inst", gatewayID: "gw-e2e",
                                   dashboardID: nil, profile: nil, createdAt: Date())
        XCTAssertTrue(PushNotificationService.keepsGatewayAcrossRelaunch("gw-e2e", installationID: "inst", records: [current]))
        XCTAssertFalse(PushNotificationService.keepsGatewayAcrossRelaunch("gw-plain", installationID: "inst", records: [current]))
        XCTAssertFalse(PushNotificationService.keepsGatewayAcrossRelaunch("gw-e2e", installationID: "other", records: [current]))
        XCTAssertFalse(PushNotificationService.keepsGatewayAcrossRelaunch("gw-e2e", installationID: "inst",
                                                                          records: [current.retired(at: Date())]))

        let key = PushNotificationService.encryptedDecisionGatewaysKey
        let saved = UserDefaults.standard.array(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        PushNotificationService.persistEncryptedGatewayID("gw-e2e", requestID: "conduit-push-2683aaaaaaaa")
        // The session map is empty for it after a relaunch; the kept copy answers.
        XCTAssertEqual(PushNotificationService.shared.relayGatewayID(forRequestID: "conduit-push-2683aaaaaaaa"), "gw-e2e")
    }

    /// Issue 2692: a row card's seal context outlives a relaunch, so a card
    /// restored with its chat is refused the same before its wait is read.
    func testARowCardsSealContextIsKeptAcrossRelaunchAndStillRefuses() throws {
        let key = PushNotificationService.rowCardSealContextsKey
        let saved = UserDefaults.standard.array(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        let dashboard = UUID()
        let context = PushNotificationService.RowCardSealContext(gatewayID: "gw-listed", dashboardID: dashboard, profile: "Atlas")
        PushNotificationService.persistRowCardSealContext(context, requestID: "conduit-row-2692a")
        PushNotificationService.persistRowCardSealContext(
            .init(gatewayID: "gw-other", dashboardID: nil, profile: "default"), requestID: "conduit-row-2692b")
        // The session map is empty after a relaunch; the kept copy answers.
        let restored = try XCTUnwrap(PushNotificationService.savedRowCardSealContext(forRequestID: "conduit-row-2692a"))
        XCTAssertEqual(restored, context)
        XCTAssertEqual(try XCTUnwrap(PushNotificationService.savedRowCardSealContext(forRequestID: "conduit-row-2692b")),
                       .init(gatewayID: "gw-other", dashboardID: nil, profile: "default"), "no dashboard is kept as none")
        // The send's own lookup falls back to the kept copy.
        XCTAssertEqual(PushNotificationService.shared.rowCardSealContext(forRequestID: "conduit-row-2692a"), context)
        XCTAssertNil(PushNotificationService.savedRowCardSealContext(forRequestID: "conduit-row-unknown"))

        let elsewhere = E2EKeyRecord(kid: "k2", secret: Data(repeating: 4, count: 32), installationID: "inst", gatewayID: "gw-atlas",
                                     dashboardID: dashboard.uuidString, profile: "atlas", createdAt: Date())
        XCTAssertTrue(PushNotificationService.rowCardAnswerRefused(context: restored, body: ["answer": "staging", "gateway_id": "gw-listed"],
                                                                   installationID: "inst", records: [elsewhere]),
                      "restored, it still refuses an unsealed answer")
    }

    /// Issue 2556: a question's row carries its card as the push did, for
    /// the chat to draw when Hermes drew none there.
    func testAQuestionsRowCarriesItsCard() throws {
        var row = needsYouWait("q1", "s2", at: 1, kind: "question")
        XCTAssertNil(try XCTUnwrap(NeedsYouItem(host: row, profile: "atlas")).card, "an older plugin sends none")
        row["decision"] = [
            "kind": "clarify", "request_id": "conduit-push-abc", "question": "Which environment?",
            "questions": [
                ["qid": "q0", "question": "Which environment?", "choices": ["staging", "production"]],
                ["qid": "q1", "question": "Anything else?"]
            ]
        ] as [String: Any]
        guard case let .clarifyBatch(requestId, questions)? = try XCTUnwrap(NeedsYouItem(host: row, profile: "atlas")).card else {
            return XCTFail("the batch's card")
        }
        XCTAssertEqual(requestId, "conduit-push-abc")
        XCTAssertEqual(questions.map(\.id), ["q0", "q1"])
        XCTAssertEqual(questions.first?.choices.map(\.value), ["staging", "production"])
        // Only the plugin's own ids are answerable through the relay.
        row["decision"] = ["kind": "clarify", "request_id": "native-1", "question": "Which?"]
        XCTAssertNil(try XCTUnwrap(NeedsYouItem(host: row, profile: "atlas")).card)
        // An approval is answered on its chat's own card.
        var approval = needsYouWait("a1", "s1", at: 1)
        approval["decision"] = ["kind": "approval", "session_key": "s1", "description": "Run it?", "choices": ["once", "deny"]] as [String: Any]
        XCTAssertNil(try XCTUnwrap(NeedsYouItem(host: approval, profile: "atlas")).card)
    }

    func testNeedsYouBannersOnlyANewWaitOutsideTheOpenChat() {
        let store = NeedsYouStore()
        let dashboard = UUID()
        func items(_ hosts: [[String: Any]], _ profile: String = "atlas") -> [NeedsYouItem] {
            hosts.compactMap { NeedsYouItem(host: $0, profile: profile) }
        }
        // The first read shows what already waited, with no banner.
        store.apply(items([needsYouWait("a1", "s1", at: 10)]), profile: "atlas", dashboardID: dashboard) { _ in false }
        XCTAssertEqual(store.items.map(\.waitID), ["a1"])
        XCTAssertNil(store.banner)
        // A new wait in another chat: a banner.
        store.apply(items([needsYouWait("a1", "s1", at: 10), needsYouWait("a2", "s2", at: 20)]),
                    profile: "atlas", dashboardID: dashboard) { _ in false }
        XCTAssertEqual(store.items.map(\.waitID), ["a2", "a1"], "newest first")
        XCTAssertEqual(store.banner?.waitID, "a2")
        // Answered anywhere: it leaves the list, and its banner goes.
        store.apply(items([needsYouWait("a1", "s1", at: 10)]), profile: "atlas", dashboardID: dashboard) { _ in false }
        XCTAssertNil(store.banner)
        // A new wait in the open chat: its card is on screen, no banner.
        store.apply(items([needsYouWait("a1", "s1", at: 10), needsYouWait("a3", "s3", at: 30)]),
                    profile: "atlas", dashboardID: dashboard) { $0.sessionIDs.contains("s3") }
        XCTAssertNil(store.banner)
        XCTAssertEqual(store.count(for: "ATLAS", matches: AppState.profilesMatch), 2)
        // Another profile's first read keeps atlas's and shows no banner.
        store.apply(items([needsYouWait("b1", "s9", at: 40)], "nahida"), profile: "nahida", dashboardID: dashboard) { _ in false }
        XCTAssertEqual(store.items.count, 3)
        XCTAssertNil(store.banner)
        XCTAssertEqual(store.count(for: "nahida", matches: AppState.profilesMatch), 1)
        // A profile gone from the strip leaves the list.
        store.forget(profilesOtherThan: ["atlas"])
        XCTAssertEqual(store.items.map(\.profile), ["atlas", "atlas"])
        // Another dashboard starts over.
        store.apply([], profile: "atlas", dashboardID: UUID()) { _ in false }
        XCTAssertTrue(store.items.isEmpty)
    }

    func testTheLoneAllChipSumsOnlyTheProfilesItLists() {
        let store = NeedsYouStore()
        let dashboard = UUID()
        func items(_ hosts: [[String: Any]], _ profile: String) -> [NeedsYouItem] {
            hosts.compactMap { NeedsYouItem(host: $0, profile: profile) }
        }
        store.apply(items([needsYouWait("a1", "s1", at: 10), needsYouWait("a2", "s2", at: 20)], "atlas"),
                    profile: "atlas", dashboardID: dashboard) { _ in false }
        store.apply(items([needsYouWait("b1", "s9", at: 30)], "nahida"),
                    profile: "nahida", dashboardID: dashboard) { _ in false }
        // Both profiles All lists: every wait counts.
        XCTAssertEqual(V2ProfileStrip.waiting(in: ["atlas", "nahida"], needsYou: store,
                                              matches: AppState.profilesMatch), 3)
        // A profile All leaves out isn't counted, and no profiles is none.
        XCTAssertEqual(V2ProfileStrip.waiting(in: ["nahida"], needsYou: store,
                                              matches: AppState.profilesMatch), 1)
        XCTAssertEqual(V2ProfileStrip.waiting(in: [], needsYou: store,
                                              matches: AppState.profilesMatch), 0)
    }

    /// Another combined dashboard's waits stay apart from this one's: the
    /// list shows both, newest first, the chips count only this one's, a
    /// new wait there banners, and one let go says nothing more.
    func testAnotherCombinedDashboardsWaitsListApartAndBanner() {
        let store = NeedsYouStore()
        let here = UUID(), there = UUID()
        store.apply([NeedsYouItem(waitID: "h1", profile: "default", kind: .question, sessionIDs: ["a"], since: Date(timeIntervalSince1970: 10))],
                    profile: "default", dashboardID: here) { _ in false }
        store.applyOther([NeedsYouItem(waitID: "t1", profile: "default", kind: .approval, sessionIDs: ["b"], since: Date(timeIntervalSince1970: 20))],
                         profile: "default", dashboardID: there)
        XCTAssertEqual(store.everyItem.map(\.waitID), ["t1", "h1"], "newest first, both")
        XCTAssertEqual(store.count(for: "default", matches: AppState.profilesMatch), 1, "the chip counts this dashboard's")
        XCTAssertNil(store.banner, "a first read there shows no banner")
        XCTAssertNotEqual(store.everyItem[0].id, NeedsYouItem(waitID: "t1", profile: "default", kind: .approval, sessionIDs: ["b"]).id,
                          "its id carries its dashboard")

        store.applyOther([
            NeedsYouItem(waitID: "t1", profile: "default", kind: .approval, sessionIDs: ["b"], since: Date(timeIntervalSince1970: 20)),
            NeedsYouItem(waitID: "t2", profile: "default", kind: .question, sessionIDs: ["c"], since: Date(timeIntervalSince1970: 30)),
        ], profile: "default", dashboardID: there)
        XCTAssertEqual(store.banner?.waitID, "t2")
        XCTAssertEqual(store.banner?.dashboardID, there)

        // The one on screen's own reads never banner it again, nor take it.
        store.apply([], profile: "default", dashboardID: here) { _ in false }
        XCTAssertEqual(store.banner?.waitID, "t2")

        store.forgetOtherDashboards(otherThan: [])
        XCTAssertNil(store.banner, "let go: its banner goes")
        XCTAssertEqual(store.everyItem.map(\.waitID), [], "and its rows")

        // Read again later, it starts over: a first read, no banner.
        store.applyOther([NeedsYouItem(waitID: "t3", profile: "default", kind: .question, sessionIDs: ["d"])], profile: "default", dashboardID: there)
        XCTAssertNil(store.banner)
        // Switched to: it's read as this dashboard's from then.
        store.reset(dashboardID: there)
        XCTAssertTrue(store.otherDashboards.isEmpty)
    }

    /// #2641's review (issue 2655): another combined dashboard's room wait
    /// counts as the open room's only from the same Hermes; another Hermes'
    /// room with the same id still banners. A chat wait goes by the open
    /// chat alone.
    func testATwinDashboardsRoomWaitIsOpenOnlyFromTheSameHermes() {
        let twin = UUID(), elsewhere = UUID()

        let room = NeedsYouItem(waitID: "w1", profile: "default", kind: .approval, sessionIDs: ["s-room"],
                                since: Date(timeIntervalSince1970: 10), roomID: "room-1")
        let chat = NeedsYouItem(waitID: "w2", profile: "default", kind: .approval, sessionIDs: ["s-chat"],
                                since: Date(timeIntervalSince1970: 20))
        let open: (NeedsYouItem) -> Bool = { _ in true }
        XCTAssertTrue(AppState.otherDashboardWaitIsOpen(room, sameHermes: { true }, isOpenChat: open))
        XCTAssertFalse(AppState.otherDashboardWaitIsOpen(room, sameHermes: { false }, isOpenChat: open), "another Hermes' room")
        XCTAssertTrue(AppState.otherDashboardWaitIsOpen(chat, sameHermes: { false }, isOpenChat: open))
        XCTAssertFalse(AppState.otherDashboardWaitIsOpen(room, sameHermes: { true }, isOpenChat: { _ in false }))
        // Another Hermes' room open in place on its own dashboard: its wait is the open room's.
        var inPlace = room
        inPlace.dashboardID = elsewhere
        XCTAssertTrue(AppState.otherDashboardWaitIsOpen(inPlace, sameHermes: { false }, isOpenChat: open,
                                                        openRoomDashboardID: elsewhere))
        XCTAssertFalse(AppState.otherDashboardWaitIsOpen(inPlace, sameHermes: { false }, isOpenChat: open,
                                                         openRoomDashboardID: twin), "another dashboard's room open")

        // Through the store: the twin's room wait for the room on screen
        // doesn't banner; another Hermes' wait under the same room id does.
        let store = NeedsYouStore()
        // A first read of each banners nothing.
        store.applyOther([], profile: "default", dashboardID: twin)
        store.applyOther([], profile: "default", dashboardID: elsewhere)
        store.applyOther([room], profile: "default", dashboardID: twin,
                         isOpenChat: { AppState.otherDashboardWaitIsOpen($0, sameHermes: { true }, isOpenChat: open) })
        XCTAssertNil(store.banner)
        let theirs = NeedsYouItem(waitID: "w9", profile: "default", kind: .approval, sessionIDs: ["s-other"],
                                  since: Date(timeIntervalSince1970: 30), roomID: "room-1")
        store.applyOther([theirs], profile: "default", dashboardID: elsewhere,
                         isOpenChat: { AppState.otherDashboardWaitIsOpen($0, sameHermes: { false }, isOpenChat: open) })
        XCTAssertEqual(store.banner?.waitID, "w9")
    }

    /// Issue 2726: another combined dashboard's profile read under a new
    /// spelling replaces its rows rather than doubling them, and one that
    /// is really gone still goes.
    func testAnotherDashboardsReCasedProfileReplacesItsRows() {
        let store = NeedsYouStore()
        let here = UUID(), there = UUID()
        store.apply([], profile: "default", dashboardID: here) { _ in false }
        store.applyOther([NeedsYouItem(waitID: "w1", profile: "Atlas", kind: .approval, sessionIDs: ["a"], since: Date(timeIntervalSince1970: 10))],
                         profile: "Atlas", dashboardID: there)
        store.applyOther([NeedsYouItem(waitID: "w1", profile: "atlas", kind: .approval, sessionIDs: ["a"], since: Date(timeIntervalSince1970: 10))],
                         profile: "atlas", dashboardID: there)
        XCTAssertEqual(store.everyItem.map(\.profile), ["atlas"], "re-cased: replaced, not doubled")
        XCTAssertNil(store.banner, "and not new")
        store.forgetOther(there, profilesOtherThan: ["ATLAS"])
        XCTAssertEqual(store.everyItem.map(\.waitID), ["w1"], "a spelling change keeps it")
        store.forgetOther(there, profilesOtherThan: ["default"])
        XCTAssertTrue(store.everyItem.isEmpty, "a profile really gone goes")

        // A twin's banner survives its wait re-listed under another spelling,
        // and clears once this dashboard lists that wait open, in any case.
        store.applyOther([], profile: "Atlas", dashboardID: there)
        store.applyOther([NeedsYouItem(waitID: "w2", profile: "Atlas", kind: .question, sessionIDs: ["b"], since: Date(timeIntervalSince1970: 20))],
                         profile: "Atlas", dashboardID: there)
        XCTAssertEqual(store.banner?.waitID, "w2")
        store.applyOther([NeedsYouItem(waitID: "w2", profile: "atlas", kind: .question, sessionIDs: ["b"], since: Date(timeIntervalSince1970: 20))],
                         profile: "atlas", dashboardID: there)
        XCTAssertEqual(store.banner?.waitID, "w2", "re-cased, still listed: the banner stays")
        store.apply([NeedsYouItem(waitID: "w2", profile: "ATLAS", kind: .question, sessionIDs: ["b"], since: Date(timeIntervalSince1970: 20))],
                    profile: "ATLAS", dashboardID: here) { _ in true }
        XCTAssertNil(store.banner, "listed open here under another spelling: the twin's banner goes")

        // Issue 2770: one wait listed here and there under two spellings is
        // one row (the banner counts no other), and a new wait there that
        // this dashboard holds under another spelling banners nothing.
        store.apply([NeedsYouItem(waitID: "w3", profile: "Atlas", kind: .approval, sessionIDs: ["c"], since: Date(timeIntervalSince1970: 30))],
                    profile: "Atlas", dashboardID: here) { _ in false }
        store.applyOther([NeedsYouItem(waitID: "w3", profile: "atlas", kind: .approval, sessionIDs: ["c"], since: Date(timeIntervalSince1970: 30))],
                         profile: "atlas", dashboardID: there)
        XCTAssertEqual(store.everyItem.filter { $0.waitID == "w3" }.count, 1, "one wait, not two spellings of it")
        XCTAssertFalse(store.banner?.waitID == "w3" && store.banner?.dashboardID == there,
                       "held here under another spelling: no banner from there")
    }

    /// One Hermes saved at two addresses, both in the group: a wait both
    /// list shows once, as this dashboard's, and banners once, from this
    /// dashboard; one in the chat on screen banners from neither (issue 2631).
    func testAWaitTwoDashboardsOfOneHermesListShowsOnce() throws {
        let store = NeedsYouStore()
        let here = UUID(), twin = UUID()
        func wait(_ id: String, _ at: Double) -> NeedsYouItem {
            NeedsYouItem(waitID: id, profile: "default", kind: .approval, sessionIDs: ["s-\(id)"],
                         since: Date(timeIntervalSince1970: at))
        }
        store.apply([wait("w1", 10)], profile: "default", dashboardID: here) { _ in false }
        store.applyOther([wait("w1", 10)], profile: "default", dashboardID: twin)
        XCTAssertEqual(store.everyItem.map(\.waitID), ["w1"])
        XCTAssertNil(store.everyItem.first?.dashboardID, "as this dashboard's")

        store.apply([wait("w1", 10), wait("w2", 20)], profile: "default", dashboardID: here) { _ in false }
        store.applyOther([wait("w1", 10), wait("w2", 20)], profile: "default", dashboardID: twin)
        XCTAssertEqual(store.banner?.waitID, "w2")
        XCTAssertNil(store.banner?.dashboardID, "the banner is this dashboard's copy")
        XCTAssertEqual(store.everyItem.map(\.waitID), ["w2", "w1"])

        // The twin's read lands first for a wait in the chat on screen.
        store.applyOther([wait("w1", 10), wait("w2", 20), wait("w3", 30)], profile: "default", dashboardID: twin,
                         isOpenChat: { $0.waitID == "w3" })
        XCTAssertEqual(store.banner?.waitID, "w2", "no banner for the chat on screen")
        XCTAssertEqual(store.everyItem.map(\.waitID), ["w3", "w2", "w1"])

        // The twin's read banners a new wait first; once dismissed, this
        // dashboard's own read of it banners nothing again.
        store.applyOther([wait("w1", 10), wait("w2", 20), wait("w3", 30), wait("w4", 40)], profile: "default", dashboardID: twin)
        let twinBanner = store.banner
        XCTAssertEqual(twinBanner?.waitID, "w4")
        store.dismissBanner(try XCTUnwrap(twinBanner))
        store.apply([wait("w1", 10), wait("w2", 20), wait("w3", 30), wait("w4", 40)], profile: "default", dashboardID: here) { _ in false }
        XCTAssertNil(store.banner, "its banner showed once, from the twin")

        // The twin banners a wait first that this dashboard's read then
        // lists as open here: the banner goes (#2754 review).
        let all = (1...5).map { wait("w\($0)", Double($0) * 10) }
        store.applyOther(all, profile: "default", dashboardID: twin)
        XCTAssertEqual(store.banner?.waitID, "w5")
        XCTAssertEqual(store.banner?.dashboardID, twin)
        store.apply(all, profile: "default", dashboardID: here) { $0.waitID == "w5" }
        XCTAssertNil(store.banner, "open here, no banner from the twin")

        // The twin listed a wait under another spelling of its profile: this
        // dashboard's own read of it banners nothing again (#2800 review).
        func spelled(_ id: String, _ profile: String) -> NeedsYouItem {
            NeedsYouItem(waitID: id, profile: profile, kind: .approval, sessionIDs: ["s-\(id)"],
                         since: Date(timeIntervalSince1970: 60))
        }
        store.apply([], profile: "atlas", dashboardID: here) { _ in false }
        store.applyOther([spelled("w6", "Atlas")], profile: "Atlas", dashboardID: twin)
        store.dismissBanner()
        store.apply([spelled("w6", "atlas")], profile: "atlas", dashboardID: here) { _ in false }
        XCTAssertNil(store.banner, "one wait under two spellings banners once")
    }

    func testNeedsYouBannerIsDismissedOnlyForItsOwnWait() {
        let store = NeedsYouStore()
        let dashboard = UUID()
        store.apply([], profile: "atlas", dashboardID: dashboard) { _ in false }
        let read = [needsYouWait("a1", "s1", at: 10)].compactMap { NeedsYouItem(host: $0, profile: "atlas") }
        store.apply(read, profile: "atlas", dashboardID: dashboard) { _ in false }
        let other = NeedsYouItem(waitID: "zz", profile: "atlas", kind: .approval, sessionIDs: ["s9"])
        store.dismissBanner(other)
        XCTAssertEqual(store.banner?.waitID, "a1")
        store.dismissBanner(read[0])
        XCTAssertNil(store.banner)
        XCTAssertEqual(store.items.count, 1, "the wait stays listed")
    }

    func testNeedsYouReadsNeverOverlapAndABurstMakesOneMoreRead() async {
        let store = NeedsYouStore()
        var reads = 0
        await store.coalescing {
            reads += 1
            guard reads == 1 else { return }
            // Two asks while the first read runs: one more read after it.
            await store.coalescing { reads += 100 }
            await store.coalescing { reads += 100 }
        }
        XCTAssertEqual(reads, 2)
    }

    /// Stage 2 of questions that don't pause the turn: a live call hears the
    /// questions the bot asked that wait past their turn, oldest first, with
    /// their choices, and is told to hand the answer to Hermes by its id.
    func testALiveCallIsToldTheQuestionsThatWaitPastTheirTurn() throws {
        func question(_ row: [String: Any]) throws -> BotWorkCoordination.Item {
            try XCTUnwrap(BotWorkCoordination.Item(row: row.merging(["kind": "proposal", "status": "open"]) { a, _ in a }))
        }
        let newer = try question(["id": "P9", "at": 3.0, "text": "Tag it now?", "actions": ["approve", "decline"]])
        let older = try question(["id": "P7", "at": 1.0, "text": " Which branch? ", "choices": ["main", "release/2.4"],
                                  "recommended": "release/2.4", "actions": ["answer"]])
        let words = try question(["id": "P8", "at": 2.0, "text": "What should it be called?", "actions": ["answer"],
                                  "source": "clarify"])
        let block = AppState.askedQuestionsBlock([newer, older, words])
        XCTAssertTrue(block.contains("- P7: «Which branch?» Choices: «main», «release/2.4». Hermes recommends «release/2.4»."))
        XCTAssertTrue(block.contains("- P9: «Tag it now?» A yes or no."))
        XCTAssertTrue(block.contains("- P8: «What should it be called?»\n"), "answered in words: no yes or no")
        let order = try ["P7", "P8", "P9"].map { try XCTUnwrap(block.range(of: "- \($0):")).lowerBound }
        XCTAssertEqual(order, order.sorted(), "oldest first")
        XCTAssertTrue(block.contains("My answer to P7"))
        XCTAssertEqual(AppState.askedQuestionsBlock([]), "")
    }

    /// A live call is told the questions that wait on the user only by a
    /// plugin that records a spoken answer, 0.191.0 or newer (issue 2985).
    /// A Watch call's read follows the same rule; a plugin that reports no
    /// list falls back to the last read, and one whose version can't be
    /// learned is told nothing it couldn't keep (issue 2980).
    func testALiveCallIsToldTheWaitingQuestionsOnlyWhenThePluginRecordsTheAnswer() async throws {
        let appState = makeQuietAppState()
        let asked = try XCTUnwrap(NeedsYouItem(question: ["id": "P7", "kind": "proposal", "status": "open", "at": 1.0,
                                                          "text": "Which branch?", "choices": ["main", "release"],
                                                          "actions": ["answer"], "session_ids": ["s1"]], profile: "atlas"))
        appState.needsYou.apply([asked], profile: "atlas", dashboardID: appState.activeDashboardID) { _ in false }
        func plugin(_ version: String, capabilities: Set<String> = [NeedsYouStore.capability]) -> NotifierPluginStatus {
            var plugin = NotifierPluginStatus(state: .reported(version: version, capabilities: capabilities))
            plugin.runtime = NotifierPluginStatus.Runtime(loadedVersion: version, restartNeeded: false, bootID: nil)
            return plugin
        }

        appState.notifierPlugin = plugin("0.190.1")
        XCTAssertFalse(appState.notifierPlugin.recordsSpokenQuestionAnswers)
        XCTAssertEqual(appState.liveAskedQuestionsInstructions(profile: "atlas"), "", "0.189-0.190 lists them but can't record an answer")
        let olderWatch = await appState.liveAskedQuestionsInstructionsReading(profile: "atlas")
        XCTAssertEqual(olderWatch, "", "nor is a Watch call told them")

        appState.notifierPlugin = plugin("0.191.0")
        XCTAssertTrue(appState.liveAskedQuestionsInstructions(profile: "atlas").contains("My answer to P7"))
        // Reported with no list: the Watch call falls back to the last read.
        appState.notifierPlugin = plugin("0.191.1", capabilities: [])
        let lastRead = await appState.liveAskedQuestionsInstructionsReading(profile: "atlas")
        XCTAssertTrue(lastRead.contains("- P7: «Which branch?»"), "the last read stands in")

        // Never learned (no connection to read it through): nothing promised.
        appState.notifierPlugin = NotifierPluginStatus(state: .unknown)
        let unknown = await appState.liveAskedQuestionsInstructionsReading(profile: "atlas")
        XCTAssertEqual(unknown, "")
    }

    func testAQuestionAnsweredHereLeavesAtOnceOnlyOnItsDashboard() throws {
        let store = NeedsYouStore()
        let dashboard = UUID()
        func asked(_ id: String, at: Double) throws -> NeedsYouItem {
            try XCTUnwrap(NeedsYouItem(question: ["id": id, "kind": "proposal", "status": "open", "at": at,
                                                  "text": "Which?", "actions": ["approve", "decline"],
                                                  "session_ids": ["s1"]], profile: "atlas"))
        }
        store.apply([try asked("P7", at: 1), try asked("P8", at: 2)], profile: "atlas", dashboardID: dashboard) { _ in false }
        store.dropAnsweredQuestion("P7", profile: "ATLAS", dashboardID: UUID())
        XCTAssertEqual(store.items.count, 2, "another dashboard's answer leaves these alone")
        store.dropAnsweredQuestion("P7", profile: "ATLAS", dashboardID: dashboard)
        XCTAssertEqual(store.items.map(\.waitID), ["asked-P8"])

        // A read already out when it was answered doesn't bring it back
        // (issue 2980).
        store.apply([try asked("P7", at: 1), try asked("P8", at: 2)], profile: "atlas", dashboardID: dashboard) { _ in false }
        XCTAssertEqual(store.items.map(\.waitID), ["asked-P8"], "an older read keeps the answered question out")

        // The same Hermes saved as another combined dashboard: its copy goes
        // at once and stays out; another Hermes' question of that id stays.
        let twin = UUID(), elsewhere = UUID()
        store.applyOther([try asked("P9", at: 3)], profile: "atlas", dashboardID: twin)
        store.applyOther([try asked("P9", at: 3)], profile: "atlas", dashboardID: elsewhere)
        store.dropAnsweredQuestion("P9", profile: "atlas", dashboardID: dashboard, alsoOn: [twin])
        XCTAssertNil(store.otherDashboards[twin], "the twin's copy went")
        XCTAssertEqual(store.otherDashboards[elsewhere]?.map(\.waitID), ["asked-P9"], "another Hermes' P9 stays")
        store.applyOther([try asked("P9", at: 3)], profile: "atlas", dashboardID: twin)
        XCTAssertNil(store.otherDashboards[twin], "the twin's older read keeps it out too")

        // Past the hold, a list that still names it shows it again.
        store.dropAnsweredQuestion("P8", profile: "atlas", dashboardID: dashboard,
                                   now: Date().addingTimeInterval(-NeedsYouStore.answeredQuestionHold - 1))
        store.apply([try asked("P8", at: 2)], profile: "atlas", dashboardID: dashboard) { _ in false }
        XCTAssertEqual(store.items.map(\.waitID), ["asked-P8"])
    }

    @MainActor
    func testPushNotificationServiceCapsRelayGatewayIDsAndRowCardSealContexts() {
        let savedRows = UserDefaults.standard.object(forKey: PushNotificationService.rowCardSealContextsKey)
        addTeardownBlock {
            if let savedRows {
                UserDefaults.standard.set(savedRows, forKey: PushNotificationService.rowCardSealContextsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PushNotificationService.rowCardSealContextsKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: PushNotificationService.rowCardSealContextsKey)

        let service = PushNotificationService()
        let dashboard = UUID()
        for index in 0..<(PushNotificationService.relayGatewayIDsLimit + 20) {
            let context = PushNotificationService.RowCardSealContext(
                gatewayID: "gw-\(index)",
                dashboardID: dashboard,
                profile: "default"
            )
            service.retainRelayGatewayID("gw-\(index)", forRequestID: "req-\(index)", sealContext: context)
        }
        XCTAssertEqual(service.cachedRelayGatewayIDCount, PushNotificationService.relayGatewayIDsLimit)
        XCTAssertEqual(service.cachedRowCardSealContextCount, PushNotificationService.rowCardSealContextsLimit)
        XCTAssertNil(service.relayGatewayID(forRequestID: "req-0"), "oldest gateway discriminator must be evicted")
        XCTAssertEqual(
            service.relayGatewayID(forRequestID: "req-\(PushNotificationService.relayGatewayIDsLimit + 19)"),
            "gw-\(PushNotificationService.relayGatewayIDsLimit + 19)"
        )
    }
}
