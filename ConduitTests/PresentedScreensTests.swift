//
//  PresentedScreensTests.swift
//  ConduitTests
//
//  Confirmations Hermes asks the phone to present (PresentedScreens.swift).
//  An extension of an existing class, so the test planner needs no new entry.
//

import CoreLocation
import XCTest
@testable import Conduit

extension AppStateVoiceCapabilityTests {
    func testPresentedConfirmParsesTheHostsPrompt() throws {
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "p1", "title": " Send to Mei? ", "preview": "**Hi Mei**, running late.",
            "action_label": "Send", "spoken_yes": ["send it", " ", "go ahead"], "session_id": "",
            "expires_at": Date().addingTimeInterval(60).timeIntervalSince1970,
        ]))
        XCTAssertEqual(prompt.title, "Send to Mei?")
        XCTAssertEqual(prompt.actionLabel, "Send")
        XCTAssertEqual(prompt.spokenYes, ["send it", "go ahead"])
        XCTAssertNil(prompt.sessionID)
        XCTAssertFalse(prompt.isExpired())
        XCTAssertNil(PresentedConfirm(json: ["id": "p2", "title": "  "]))
        XCTAssertNil(PresentedConfirm(json: ["title": "No id"]))
    }

    func testPresentedConfirmNeedsTheUsersOwnYes() {
        let prompt = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send", spokenYes: ["send it"])
        XCTAssertTrue(prompt.isConfirmed(by: "yes"))
        XCTAssertTrue(prompt.isConfirmed(by: "Send it."))
        XCTAssertTrue(prompt.isConfirmed(by: "Yes, send it please"))
        XCTAssertFalse(prompt.isConfirmed(by: "send it?"))
        XCTAssertFalse(prompt.isConfirmed(by: "don't send it"))
        XCTAssertFalse(prompt.isConfirmed(by: "send it to Alex instead"))
        XCTAssertFalse(prompt.isConfirmed(by: "what does it say"))
        XCTAssertFalse(prompt.isConfirmed(by: ""))
    }

    func testPresentedConfirmRefusalsNeverConfirmWhateverHermesListedAsAYes() {
        let refusals = ["no", "cancel", "wait", "never", "not", "absolutely not", "definitely not", "of course not",
                        "i don't want it", "hell no", "that's a no"]
        let prompt = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                      spokenYes: ["send it", "no problem"] + refusals)
        for refusal in refusals {
            let listed = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                          spokenYes: [refusal])
            XCTAssertFalse(listed.isConfirmed(by: refusal), refusal)
            XCTAssertFalse(listed.isConfirmed(by: refusal.capitalized + "."), refusal)
        }
        // A genuine yes still confirms, a no-led one included.
        XCTAssertTrue(prompt.isConfirmed(by: "send it"))
        XCTAssertTrue(prompt.isConfirmed(by: "No problem"))
        XCTAssertTrue(prompt.isConfirmed(by: "yes"))
    }

    func testPresentedConfirmRefusalVerbsNeverConfirmWhateverHermesListedAsAYes() {
        // A refusal said with its verb, in each shipped language.
        let refusals = ["reject", "Reject it.", "deny", "refuse", "decline", "I decline",
                        "ablehnen", "lehne ab", "rechazar", "recházalo", "refuser", "je refuse", "rejeter",
                        "recusar", "rejeita", "отклонить", "отклони", "rifiuta", "odrzuć", "reddet", "tolak",
                        "거절", "거절해요", "拒绝", "拒絕", "拒否します"]
        for refusal in refusals {
            let listed = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                          spokenYes: [refusal])
            XCTAssertFalse(listed.isConfirmed(by: refusal), refusal)
        }
        let prompt = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                      spokenYes: ["send it"])
        XCTAssertTrue(prompt.isConfirmed(by: "send it"))
    }

    func testPresentedConfirmARefusalAnywhereInTheWordsNeverConfirms() {
        // Not at the start, or said only through the verb: still a no.
        let refusals = ["不", "不不不", "Momento", "Sekunde", "Sebentar", "send it, no wait", "yes, send it, no wait", "send it. wait", "send it later, not now", "please cancel",
                        "raczej nie", "chyba nie", "şimdi gönderme", "нет, не отправляй",
                        "지금 보내지 마", "보내지마세요", "보내지 않을래요", "그건 하지 말아요",
                        "我不想发", "先别发", "現在別發", "送らないで", "送信しないでください", "やっぱりやめて"]
        for refusal in refusals {
            let listed = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                          spokenYes: [refusal])
            XCTAssertFalse(listed.isConfirmed(by: refusal), refusal)
        }
        // A phrase in any shipped language that says yes still confirms.
        // A negating character or a length of time inside a yes isn't a no.
        for yes in ["send it", "envíalo", "wyślij", "gönder", "보내 줘", "发吧", "送って", "the second one",
                    "沒問題", "没有问题", "特别好，发吧", "发给别人", "不错，发吧", "問題ありません", "すみません、送って"] {
            let listed = PresentedConfirm(id: "p1", title: "Send to Mei?", preview: "", actionLabel: "Send",
                                          spokenYes: [yes])
            XCTAssertTrue(listed.isConfirmed(by: yes), yes)
        }
    }

    func testAVoiceConfirmNeedsWordsFromAfterThePanelAndYieldsToATap() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p1", "title": "Send?", "preview": "Hi", "action_label": "Send",
                                      "spoken_yes": ["send it"]]]]
        }
        let prompt = try XCTUnwrap(sync.prompts.first)

        // A yes from before the panel appeared answers something else.
        let earlier = UUID()
        sync.noteShown(prompt, userTurn: earlier)
        var confirmed = false
        let stale = await PresentVoiceTool.run(["action": "confirm", "id": prompt.id], sync: sync,
                                               lastUserTurn: { (earlier, "yes") }) { _, _ in confirmed = true }
        XCTAssertNotNil(stale["error"])
        XCTAssertFalse(confirmed)

        // A turn the model's words split, folded into its first piece: the
        // panel noted against a later piece showed during it.
        let firstPiece = UUID(), laterPiece = UUID()
        let foldSync = PresentedScreensSync(defaults: defaults)
        await foldSync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p2", "title": "Send?", "preview": "Hi", "action_label": "Send",
                                      "spoken_yes": ["send it"]]]]
        }
        let folding = try XCTUnwrap(foldSync.prompts.first)
        foldSync.noteShown(folding, userTurn: laterPiece)
        foldSync.userTurnFolded([laterPiece], into: firstPiece)
        let folded = await PresentVoiceTool.run(["action": "confirm", "id": folding.id], sync: foldSync,
                                                lastUserTurn: { (firstPiece, "send it") }) { _, _ in confirmed = true }
        XCTAssertNotNil(folded["error"])
        XCTAssertFalse(confirmed)
        // Folded while the tool waits for the words: the fold still counts.
        let waitingPiece = UUID(), keptPiece = UUID()
        let refold = PresentedScreensSync(defaults: defaults)
        await refold.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p3", "title": "Send?", "preview": "Hi", "action_label": "Send",
                                      "spoken_yes": ["send it"]]]]
        }
        let midWait = try XCTUnwrap(refold.prompts.first)
        refold.noteShown(midWait, userTurn: waitingPiece)
        var reads = 0
        let foldedMidWait = await PresentVoiceTool.run(["action": "confirm", "id": midWait.id], sync: refold, lastUserTurn: {
            reads += 1
            guard reads > 1 else { return (keptPiece, "hmm") }
            refold.userTurnFolded([waitingPiece], into: keptPiece)
            return (keptPiece, "send it")
        }) { _, _ in confirmed = true }
        XCTAssertNotNil(foldedMidWait["error"])
        XCTAssertFalse(confirmed)

        // Tapped Not now while the spoken words were on their way: the tap stands.
        var calls = 0
        let tapped = await PresentVoiceTool.run(["action": "confirm", "id": prompt.id], sync: sync, lastUserTurn: {
            calls += 1
            if calls == 1 {
                sync.answer(prompt, outcome: .declined, via: .tap)
                return (UUID(), "hmm")
            }
            return (UUID(), "yes")
        }) { _, _ in confirmed = true }
        XCTAssertNotNil(tapped["error"])
        XCTAssertFalse(confirmed)
        XCTAssertTrue(sync.prompts.isEmpty)

        // A second tap on the panel already gone doesn't change the answer.
        sync.answer(prompt, outcome: .confirmed, via: .tap)
        let all = defaults.dictionary(forKey: "conduit.presentedScreens.results.v1") as? [String: [[String: Any]]]
        XCTAssertEqual(all?["host|default"]?.first?["outcome"] as? String, "declined")
    }

    /// Answered from its notification (issue 5409): its panel goes and
    /// nothing is left to report.
    func testAConfirmationAnsweredFromItsNotificationLeavesThePanel() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var waiting: Set<String>?
        sync.onWaiting = { _, _, ids, _ in waiting = ids }
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p1", "title": "Send?", "preview": "Hi", "action_label": "Send"],
                                     ["id": "p2", "title": "Buy?", "preview": "Hi", "action_label": "Buy"]]]
        }
        XCTAssertEqual(waiting, ["p1", "p2"])
        // The same id from another profile or dashboard is another confirmation.
        sync.drop(id: "p1", profile: "coder", far: nil)
        sync.drop(id: "p1", profile: "default", far: UUID())
        XCTAssertEqual(sync.prompts.map(\.id), ["p1", "p2"])
        sync.drop(id: "p1", profile: "Default", far: nil)
        XCTAssertEqual(sync.prompts.map(\.id), ["p2"])
        // An exchange that was already on its way still lists it: it stays gone.
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p1", "title": "Send?", "preview": "Hi", "action_label": "Send"],
                                     ["id": "p2", "title": "Buy?", "preview": "Hi", "action_label": "Buy"],
                                     ["id": "p3", "title": "Merge?", "preview": "Hi", "action_label": "Merge"]]]
        }
        XCTAssertEqual(sync.prompts.map(\.id), ["p2", "p3"])
        // The one whose notification was tapped shows first, listed already or not yet.
        sync.show(id: "p3", profile: "default", far: nil)
        XCTAssertEqual(sync.current?.id, "p3")
        sync.show(id: "p4", profile: "default", far: nil)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p2", "title": "Buy?", "preview": "Hi", "action_label": "Buy"],
                                     ["id": "p4", "title": "Pay?", "preview": "Hi", "action_label": "Pay"]]]
        }
        XCTAssertEqual(sync.current?.id, "p4")
        let kept = defaults.dictionary(forKey: "conduit.presentedScreens.results.v1") as? [String: [[String: Any]]]
        XCTAssertNil(kept?["host|default"])
    }

    /// A live call's decline is the user's too (issue 2039): the model
    /// can't turn a confirmation down on its own judgment, or on words from
    /// before the panel appeared, and the panel stays for their tap.
    func testAVoiceDeclineNeedsTheUsersOwnNoFromAfterThePanel() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p1", "title": "Send?", "preview": "Hi", "action_label": "Send",
                                      "spoken_yes": ["send it"]]]]
        }
        let prompt = try XCTUnwrap(sync.prompts.first)
        let earlier = UUID()
        sync.noteShown(prompt, userTurn: earlier)
        var declined = false

        // Words with no no in them, or a no from before it appeared, decline nothing.
        let unasked = await PresentVoiceTool.run(["action": "decline", "id": prompt.id], sync: sync,
                                                 lastUserTurn: { (UUID(), "what's the weather like") }) { _, _ in declined = true }
        XCTAssertNotNil(unasked["error"])
        let stale = await PresentVoiceTool.run(["action": "decline", "id": prompt.id], sync: sync,
                                               lastUserTurn: { (earlier, "no") }) { _, _ in declined = true }
        XCTAssertNotNil(stale["error"])
        XCTAssertFalse(declined)
        XCTAssertEqual(sync.prompts.map(\.id), ["p1"], "it stays on screen for the user")

        // So the user's tap still answers it.
        sync.answer(prompt, outcome: .confirmed, via: .tap)
        let all = defaults.dictionary(forKey: "conduit.presentedScreens.results.v1") as? [String: [[String: Any]]]
        XCTAssertEqual(all?["host|default"]?.first?["outcome"] as? String, "confirmed")

        // A no-led yes isn't a no; a no, not now or don't send is.
        XCTAssertFalse(prompt.isDeclined(by: "No problem"))
        XCTAssertFalse(prompt.isDeclined(by: "No problem at all"))
        XCTAssertFalse(prompt.isDeclined(by: "not a problem"))
        XCTAssertFalse(prompt.isDeclined(by: "I don't know"))
        XCTAssertFalse(prompt.isDeclined(by: "I do not know"))
        XCTAssertFalse(prompt.isDeclined(by: "no idea"))
        XCTAssertFalse(prompt.isDeclined(by: "Yeah, send it, no problem"))
        XCTAssertFalse(prompt.isDeclined(by: "Yes, that's fine, no problem"))
        XCTAssertFalse(prompt.isDeclined(by: "I have no problem with that"))
        XCTAssertFalse(prompt.isDeclined(by: "I don't remember"))
        XCTAssertFalse(prompt.isDeclined(by: "send it, no rush"))
        XCTAssertFalse(prompt.isDeclined(by: "send it"))
        // A question with a not in it asks; it doesn't answer.
        XCTAssertFalse(prompt.isDeclined(by: "shouldn't we check the address first?"))
        XCTAssertFalse(prompt.isDeclined(by: "can't we wait？"))
        // A refusal verb under a not, or in a question missing its "?".
        XCTAssertFalse(prompt.isDeclined(by: "I wouldn't decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "I never refuse"))
        XCTAssertFalse(prompt.isDeclined(by: "should we decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "how about we decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "what about we decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "do we decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "have we declined it"))
        XCTAssertFalse(prompt.isDeclined(by: "who declined it"))
        XCTAssertFalse(prompt.isDeclined(by: "don't decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "do not reject it"))
        XCTAssertFalse(prompt.isDeclined(by: "可以拒绝吗"))
        XCTAssertFalse(prompt.isDeclined(by: "断ってもいいか"))
        XCTAssertFalse(prompt.isDeclined(by: "我不拒绝"))
        XCTAssertFalse(prompt.isDeclined(by: "断らない"))
        XCTAssertFalse(prompt.isDeclined(by: "I don't want to decline it"))
        XCTAssertFalse(prompt.isDeclined(by: "I haven't declined it yet"))
        // A wait holds, and a wait with a change asks for the change.
        XCTAssertFalse(prompt.isDeclined(by: "hold on"))
        XCTAssertFalse(prompt.isDeclined(by: "Wait, make it Wednesday"))
        XCTAssertFalse(prompt.isDeclined(by: "No, make it for Alex"))
        XCTAssertFalse(prompt.isDeclined(by: "Well, no, make it for Alex"))
        XCTAssertFalse(prompt.isDeclined(by: "Oh, no, make it Wednesday"))
        XCTAssertFalse(prompt.isDeclined(by: "Не надо, сделай для Алекса"))
        XCTAssertFalse(prompt.isDeclined(by: "Never mind, make it for Alex"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it to Alex; send it to Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it to Alex and send it to Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it to Alex. Send it to Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it, send it to Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it to Alex, send it to Hermes"))
        XCTAssertFalse(prompt.isDeclined(by: "Cancel the email, send it"))
        XCTAssertFalse(prompt.isDeclined(by: "I refuse, send it to Bob instead"))
        XCTAssertFalse(prompt.isDeclined(by: "No, Alex declined it"))
        XCTAssertFalse(prompt.isDeclined(by: "No lo rechazo"))
        XCTAssertFalse(prompt.isDeclined(by: "No cancelar el envío"))
        XCTAssertFalse(prompt.isDeclined(by: "No, no lo rechazo"))
        XCTAssertFalse(prompt.isDeclined(by: "No, no cancelar el envío"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't cancel the email"))
        XCTAssertFalse(prompt.isDeclined(by: "Bitte nicht abbrechen"))
        XCTAssertFalse(prompt.isDeclined(by: "不要取消"))
        XCTAssertFalse(prompt.isDeclined(by: "No, send it"))
        XCTAssertFalse(prompt.isDeclined(by: "不用发愁"))
        XCTAssertFalse(prompt.isDeclined(by: "Not now, send it"))
        XCTAssertFalse(prompt.isDeclined(by: "Not yet, go ahead"))
        XCTAssertFalse(prompt.isDeclined(by: "Storniere es nicht"))
        XCTAssertFalse(prompt.isDeclined(by: "Storniere es bitte nicht"))
        XCTAssertFalse(prompt.isDeclined(by: "Abbrechen bitte nicht"))
        XCTAssertFalse(prompt.isDeclined(by: "거절할까요"))
        XCTAssertFalse(prompt.isDeclined(by: "취소할까요"))
        for yes in ["No send it", "No wait send it", "No go ahead", "No wait, go ahead", "No do it", "No, do it", "Um no do it"] {
            XCTAssertFalse(prompt.isDeclined(by: yes), yes)
        }
        XCTAssertFalse(prompt.isDeclined(by: "不，发吧"))
        XCTAssertFalse(prompt.isDeclined(by: "不，不要取消"))
        XCTAssertFalse(prompt.isDeclined(by: "不要 拒绝"))
        XCTAssertFalse(prompt.isDeclined(by: "不要，拒绝"))
        XCTAssertFalse(prompt.isDeclined(by: "不 拒绝"))
        XCTAssertFalse(prompt.isDeclined(by: "No, go ahead"))
        XCTAssertFalse(prompt.isDeclined(by: "No rechazo la oferta"))
        XCTAssertFalse(prompt.isDeclined(by: "Don't send it to Alex\nsend it to Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "不要，改到周三"))
        XCTAssertFalse(prompt.isDeclined(by: "我不想发给Alex，发给Bob"))
        XCTAssertFalse(prompt.isDeclined(by: "我没有说不发"))
        XCTAssertFalse(prompt.isDeclined(by: "送らないでとは言ってない"))
        // A Chinese or Japanese question, and one in another language.
        XCTAssertFalse(prompt.isDeclined(by: "取消吗"))
        XCTAssertFalse(prompt.isDeclined(by: "不发吗"))
        XCTAssertFalse(prompt.isDeclined(by: "要不要发"))
        XCTAssertFalse(prompt.isDeclined(by: "取消呢"))
        XCTAssertFalse(prompt.isDeclined(by: "取消吗，谢谢"))
        XCTAssertFalse(prompt.isDeclined(by: "Soll ich es ablehnen"))
        XCTAssertFalse(prompt.isDeclined(by: "Czy mam odrzucić"))
        XCTAssertFalse(prompt.isDeclined(by: "hold on, I'm not ready"))
        XCTAssertFalse(prompt.isDeclined(by: "wait, the address isn't right"))
        // Not knowing, in the other shipped languages.
        for unsure in ["No sé", "Não sei", "Tidak tahu", "Je ne sais pas", "Ich weiß nicht", "不知道", "わからない",
                       "Don't know", "Don't remember", "Do not know"] {
            XCTAssertFalse(prompt.isDeclined(by: unsure), unsure)
        }
        XCTAssertTrue(PresentVoiceTool.note(for: prompt).contains("with confirm or decline and its id"))
        // GPT-Live may have no tool to answer with: Conduit answers from the
        // user's words, and its model waits to hear how it went (issue 4605).
        let gptNote = PresentVoiceTool.note(for: prompt, mode: .gptLive)
        XCTAssertFalse(gptNote.contains(PresentVoiceTool.name))
        XCTAssertTrue(gptNote.contains("never say it's sent or done before Conduit says it was confirmed"))
        XCTAssertEqual(prompt.spokenAnswer("send it"), .confirmed)
        XCTAssertEqual(prompt.spokenAnswer("Yes"), .confirmed)
        XCTAssertEqual(prompt.spokenAnswer("Don't send it"), .declined)
        XCTAssertNil(prompt.spokenAnswer("send it, no wait"))
        XCTAssertNil(prompt.spokenAnswer("yes, send it, no wait"))
        XCTAssertEqual(prompt.spokenAnswer("No thanks"), .declined)
        // A phrase that opens with a yes word is still its own phrase.
        let goAhead = PresentedConfirm(id: "p2", title: "Send?", preview: "", actionLabel: "Send", spokenYes: ["go ahead"])
        XCTAssertNil(goAhead.spokenAnswer("go ahead, no wait"))
        XCTAssertNil(goAhead.spokenAnswer("yes, go ahead, no wait"))
        // A refusal Hermes listed as a yes still declines.
        let listedNo = PresentedConfirm(id: "p3", title: "Send?", preview: "", actionLabel: "Send", spokenYes: ["no"])
        XCTAssertEqual(listedNo.spokenAnswer("no"), .declined)
        // A phrase that is a bare yes with a not in it ("pas de problème")
        // is still its own phrase taken back.
        let pasDeProbleme = PresentedConfirm(id: "p4", title: "Send?", preview: "", actionLabel: "Send",
                                             spokenYes: ["pas de problème"])
        XCTAssertNil(pasDeProbleme.spokenAnswer("pas de problème, non"))
        XCTAssertEqual(pasDeProbleme.spokenAnswer("non"), .declined)
        // Issue 4663: only a phrase that would confirm alone is taken back.
        // A Link question with nothing to Share confirms on nothing, and a
        // listed phrase written as a question isn't a yes: a no after either
        // declines as a plain no does.
        let question = PresentedConfirm(id: "p5", title: "Share?", preview: "", actionLabel: "Share",
                                        spokenYes: ["go ahead"], link: PresentedLink(id: "l1", name: "Ana", share: false))
        XCTAssertEqual(question.spokenAnswer("go ahead, no wait"), .declined)
        let asked = PresentedConfirm(id: "p6", title: "Send?", preview: "", actionLabel: "Send", spokenYes: ["send it?"])
        XCTAssertEqual(asked.spokenAnswer("send it, no wait"), .declined)
        // Room work takes only its phrase, never a bare yes: "pas de
        // problème", a bare yes with a not in it, declines there.
        let roomWork = PresentedConfirm(id: "p7", title: "Start?", preview: "", actionLabel: "Start",
                                        spokenYes: ["pas de problème"],
                                        room: PresentedRoom(id: "zoo-trip", name: "Zoo trip", work: true))
        XCTAssertEqual(roomWork.spokenAnswer("pas de problème, non"), .declined)
        XCTAssertNil(prompt.spokenAnswer("Should I send it?"))
        XCTAssertNil(prompt.spokenAnswer("What's the weather?"))
        XCTAssertTrue(PresentVoiceTool.spokenAnswerNote(prompt, outcome: .confirmed, answered: true).contains("don't say it's sent or done"))
        XCTAssertTrue(PresentVoiceTool.spokenAnswerNote(prompt, outcome: .confirmed, answered: false).contains("already answered on the screen"))
        for no in ["no", "Not now.", "don't send it", "cancel", "decline", "decline it", "I refuse", "not yet", "nein", "不要", "拒绝", "先不",
                   "Don't share", "Don't answer", "Don't start", "Don't send the email", "Cancel the email", "No, forget it",
                   "Cancel the email, please", "Cancel the email.", "我不想发", "送らないで",
                   "Please cancel the email", "No, cancel the email", "Don't send it, thanks", "Decline it, please",
                   "No, I refuse", "No, thanks, cancel the email", "No, lo rechazo", "不要发", "不用发", "不要发短信", "别发微信", "不用发个消息", "Storniere es", "Anula el envío", "我不想发送", "不要發送", "No way", "No chance", "不，拒绝", "いや、断る", "No thanks", "No don't send it", "No do not send it"] {
            XCTAssertTrue(prompt.isDeclined(by: no), no)
        }
    }

    /// A no said after the panel appeared declines it.
    func testAVoiceDeclineTakesTheUsersNo() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p1", "title": "Send?", "preview": "Hi", "action_label": "Send"]]]
        }
        let prompt = try XCTUnwrap(sync.prompts.first)
        sync.noteShown(prompt, userTurn: UUID())
        var outcome: PresentedConfirmOutcome?
        let said = await PresentVoiceTool.run(["action": "decline", "id": prompt.id], sync: sync,
                                              lastUserTurn: { (UUID(), "No, not now") }) { _, answer in outcome = answer }
        XCTAssertEqual(said["result"], "Declined. Hermes won't do it.")
        XCTAssertEqual(outcome, .declined)

        // A no still on its way when the model called is waited for.
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "p2", "title": "Send?", "preview": "Hi", "action_label": "Send",
                                      "spoken_yes": ["send it"]]]]
        }
        let next = try XCTUnwrap(sync.prompts.first { $0.id == "p2" })
        sync.noteShown(next, userTurn: UUID())
        var calls = 0
        outcome = nil
        let late = await PresentVoiceTool.run(["action": "decline", "id": next.id], sync: sync, lastUserTurn: {
            calls += 1
            return calls == 1 ? (UUID(), "what's the weather like") : (UUID(), "No, not now")
        }) { _, answer in outcome = answer }
        XCTAssertGreaterThan(calls, 1)
        XCTAssertEqual(late["result"], "Declined. Hermes won't do it.")
        XCTAssertEqual(outcome, .declined)
    }

    /// Answers still waiting for a dashboard's host, Say instead's words
    /// included, go when it's signed out of; another dashboard's stay
    /// (issue 2041).
    func testUnsentAnswersGoWithTheirDashboard() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        let leaving = UUID(), staying = UUID()
        for dashboard in [leaving, staying] {
            await sync.sync(dashboard: dashboard.uuidString, profile: "default", installationID: "install-1") { _, _ in
                ["ok": true, "prompts": [["id": "p-\(dashboard.uuidString)", "title": "Share?", "preview": "",
                                          "action_label": "Share"]]]
            }
            let prompt = try XCTUnwrap(sync.prompts.first)
            sync.answer(prompt, outcome: .edit, via: .tap, editText: "Tell them Thursday")
        }
        func scopes() -> Set<String> {
            Set((defaults.dictionary(forKey: "conduit.presentedScreens.results.v1") ?? [:]).keys)
        }
        XCTAssertEqual(scopes(), ["\(leaving.uuidString)|default", "\(staying.uuidString)|default"])

        sync.forgetAnswers(dashboardID: leaving)
        XCTAssertEqual(scopes(), ["\(staying.uuidString)|default"])
        sync.forgetAnswers(dashboardID: nil)
        XCTAssertNil(defaults.object(forKey: "conduit.presentedScreens.results.v1"))
    }

    /// The request holds the dashboard bridge: a finished sync keeps
    /// nothing of it, like the agent settings sync.
    func testAFinishedSyncKeepsNoHoldOnItsRequest() async throws {
        final class Bridge {}
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        weak var released: Bridge?
        do {
            let bridge = Bridge()
            released = bridge
            await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
                withExtendedLifetime(bridge) {}
                return ["ok": true, "prompts": []]
            }
        }
        XCTAssertNil(released, "The sync let go of its request and the bridge it holds")
    }

    func testAGoConfirmationCarriesWhereMapsOpens() async throws {
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "p1", "title": "Directions to Heathrow?", "action_label": "Go",
            "maps": ["to": " Heathrow Terminal 5 ", "mode": "transit"],
        ]))
        XCTAssertEqual(prompt.maps, PresentedMapsTarget(to: "Heathrow Terminal 5", mode: .transit))
        XCTAssertEqual(PresentedConfirm(json: ["id": "p2", "title": "Go?", "maps": ["to": "Paris"]])?.maps?.mode, .driving)
        XCTAssertNil(PresentedConfirm(json: ["id": "p3", "title": "Go?", "maps": ["to": "Paris", "mode": "rocket"]])?.maps)
        XCTAssertEqual(PresentedConfirm(json: ["id": "p5", "title": "Go?", "maps": ["to": "Paris", "mode": "Walking"]])?.maps?.mode, .walking)
        XCTAssertNil(PresentedConfirm(json: ["id": "p4", "title": "Send?"])?.maps)

        // Each exchange tells the host this Conduit opens Apple Maps for them.
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sent: [String: Any] = [:]
        await PresentedScreensSync(defaults: defaults).sync(dashboard: "host", profile: "default",
                                                            installationID: "install-1") { _, body in
            sent = body
            return ["ok": true, "prompts": []]
        }
        XCTAssertEqual(sent["features"] as? [String], ["maps-navigate", "show-cards", "chat-cards", "info-cards", "media-cards", "live-cards", "text-drafts", "email-texts", "board-cards", "room-boards", "diff-cards", "composed-cards", "review-cards", "room-asks", "link-asks", "room-work", "pulse-looks", "pulse-more-shapes", "placed-boards", "reply-html", "pc-asks", "run-asks", "pulse-added", "local-card-media", "live-card-frames", "pulse-prep", "card-code", "ui-cards", "card-pictures", "card-data", "card-pages", "card-charts"])
    }

    func testRunWorksAskIsARoomsAskToStartWork() throws {
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "w1", "title": "Start “Compare flights”?", "preview": "Compare the three flights.",
            "action_label": "Start", "spoken_yes": ["start it"], "session_id": "room_abc",
            "room": ["id": "zoo-trip", "name": "Zoo trip", "work": true],
        ]))
        XCTAssertEqual(prompt.room, PresentedRoom(id: "zoo-trip", name: "Zoo trip", work: true))
        XCTAssertTrue(prompt.isAsk, "answered with Change it, never an Edit into the room's hidden chat")
        XCTAssertEqual(PresentVoiceTool.describe(prompt)["starts_work_for_room"] as? String, "Zoo trip")
        XCTAssertNil(PresentVoiceTool.describe(prompt)["room"])
        XCTAssertEqual(PresentedConfirm(json: ["id": "p", "title": "Share?", "room": ["id": "r", "work": "yes"]])?.room?.work,
                       false, "only a true work flag")
        XCTAssertEqual(PresentVoiceTool.describe(prompt)["plain_yes_counts"] as? Bool, false)
        // A plain yes may have answered something else: work starts only on its phrase.
        XCTAssertFalse(prompt.isConfirmed(by: "yes", bareYes: false))
        XCTAssertTrue(prompt.isConfirmed(by: "Yes, start it"))
        XCTAssertEqual(SpokenApprovals.answer("Yes", waiting: SpokenApprovals.Waiting(presented: [prompt]))?.approve, nil)
        XCTAssertEqual(SpokenApprovals.answer("Start it", waiting: SpokenApprovals.Waiting(presented: [prompt]))?.approve, true)
        XCTAssertEqual(SpokenApprovals.answer("Don't start.", waiting: SpokenApprovals.Waiting(presented: [prompt]))?.approve, false)
        XCTAssertNil(SpokenApprovals.answer("Don't start, look at trains", waiting: SpokenApprovals.Waiting(presented: [prompt])))
        let send = try XCTUnwrap(PresentedConfirm(json: [
            "id": "w2", "title": "Send to W1?", "preview": "Add the toilets.", "action_label": "Send",
            "spoken_yes": ["send it"], "session_id": "room_abc", "room": ["id": "zoo-trip", "name": "Zoo trip", "work": true],
        ]))
        XCTAssertEqual(PresentVoiceTool.describe(send)["sends_to_work_for_room"] as? String, "Zoo trip")
        XCTAssertNil(PresentVoiceTool.describe(send)["starts_work_for_room"])
        XCTAssertEqual(SpokenApprovals.answer("don't send it", waiting: SpokenApprovals.Waiting(presented: [send]))?.approve, false)
    }

    func testAVoiceConfirmOfRoomWorkNeedsItsPhrase() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1") { _, _ in
            ["ok": true, "prompts": [["id": "w1", "title": "Start “Compare flights”?", "preview": "Compare them.",
                                      "action_label": "Start", "spoken_yes": ["start it"], "session_id": "room_abc",
                                      "room": ["id": "zoo-trip", "name": "Zoo trip", "work": true]]]]
        }
        let prompt = try XCTUnwrap(sync.prompts.first)
        sync.noteShown(prompt, userTurn: UUID())
        var outcome: PresentedConfirmOutcome?
        let plain = await PresentVoiceTool.run(["action": "confirm", "id": prompt.id], sync: sync,
                                               lastUserTurn: { (UUID(), "yes") }) { _, answer in outcome = answer }
        XCTAssertEqual(plain["error"], "Not confirmed: a plain yes doesn't start work. Ask the user to say \"start it\", and confirm only after they do.",
                       "a plain yes never starts work")
        XCTAssertNil(outcome)
        let said = await PresentVoiceTool.run(["action": "confirm", "id": prompt.id], sync: sync,
                                              lastUserTurn: { (UUID(), "start it") }) { _, answer in outcome = answer }
        XCTAssertNil(said["error"])
        XCTAssertEqual(outcome, .confirmed)
    }

    func testARoomsAskNamesItsRoomAndSaysInsteadWithTheWords() async throws {
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "p1", "title": "Laifu asks whether you're free on the 22nd", "preview": "You're free all day.",
            "action_label": "Share", "spoken_yes": ["share it"], "session_id": "room_abc",
            "room": ["id": "zoo-trip", "name": " Zoo trip "],
        ]))
        XCTAssertEqual(prompt.room, PresentedRoom(id: "zoo-trip", name: "Zoo trip"))
        XCTAssertTrue(prompt.isConfirmed(by: "Share it."))
        // A room without an id is still a room's ask (no Edit into the room's hidden chat).
        XCTAssertEqual(PresentedConfirm(json: ["id": "p2", "title": "Send?", "room": ["name": "No id"]])?.room,
                       PresentedRoom(id: "", name: "No id"))
        let unnamed = try XCTUnwrap(PresentedConfirm(json: ["id": "p4", "title": "Send?", "room": ["id": "r"]]))
        XCTAssertEqual(PresentVoiceTool.describe(unnamed)["room"] as? String, "a room")
        XCTAssertNil(PresentedConfirm(json: ["id": "p3", "title": "Send?"])?.room)
        XCTAssertEqual(PresentVoiceTool.describe(prompt)["room"] as? String, "Zoo trip")

        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var bodies: [[String: Any]] = []
        let room: [String: Any] = ["id": "zoo-trip", "name": "Zoo trip"]
        let listed: [[String: Any]] = [
            ["id": "p1", "title": "Laifu asks", "action_label": "Share", "room": room],
            ["id": "p2", "title": "Mona asks", "action_label": "Share", "room": room],
            ["id": "p3", "title": "Noor asks", "action_label": "Share", "room": room],
        ]
        let exchange: PresentedScreensSync.Request = { _, body in
            bodies.append(body)
            let prompts: [[String: Any]] = bodies.count == 1 ? listed : []
            return ["ok": true, "prompts": prompts]
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let first = try XCTUnwrap(sync.prompts.first { $0.id == "p1" })
        let second = try XCTUnwrap(sync.prompts.first { $0.id == "p2" })
        let third = try XCTUnwrap(sync.prompts.first { $0.id == "p3" })
        sync.answer(first, outcome: .edit, via: .tap, editText: "  Only the afternoon.  ")
        // Say instead with nothing typed sends no words (the host reads it as Don't share).
        sync.answer(second, outcome: .edit, via: .tap, editText: "   ")
        sync.answer(third, outcome: .edit, via: .tap, editText: String(repeating: "a", count: 2_500))
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let results = try XCTUnwrap(bodies.last?["results"] as? [[String: Any]])
        XCTAssertEqual(results.first { $0["id"] as? String == "p1" }?["edit_text"] as? String, "Only the afternoon.")
        XCTAssertEqual(results.first { $0["id"] as? String == "p1" }?["outcome"] as? String, "edit")
        XCTAssertNil(results.first { $0["id"] as? String == "p2" }?["edit_text"])
        XCTAssertEqual((results.first { $0["id"] as? String == "p3" }?["edit_text"] as? String)?.count, 2_000)
    }

    func testALinksAskNamesThemAndSharesOnlyAnAnswerThereIs() async throws {
        let answer = try XCTUnwrap(PresentedConfirm(json: [
            "id": "p1", "title": "Free on 2026-11-22?", "preview": "Busy 22:00-24:00 on 2026-11-22.",
            "action_label": "Share", "spoken_yes": ["share it"],
            "link": ["id": "lnk_1", "name": " Laifu ", "share": true],
        ]))
        XCTAssertEqual(answer.link, PresentedLink(id: "lnk_1", name: "Laifu", share: true))
        XCTAssertTrue(answer.isAsk)
        XCTAssertTrue(answer.canConfirm)
        XCTAssertTrue(answer.isConfirmed(by: "Share it."))
        XCTAssertEqual(PresentVoiceTool.describe(answer)["asked_by"] as? String, "Laifu's Hermes")
        XCTAssertNil(PresentVoiceTool.describe(answer)["can_confirm"])

        // Their question has no answer to Share: no yes confirms it, by voice or otherwise.
        let question = try XCTUnwrap(PresentedConfirm(json: [
            "id": "p2", "title": "Laifu's Hermes asks", "preview": "Can Laifu borrow the tent?",
            "action_label": "Share", "link": ["id": "lnk_1", "name": "Laifu", "share": false],
        ]))
        XCTAssertFalse(question.canConfirm)
        XCTAssertFalse(question.isConfirmed(by: "yes"))
        XCTAssertEqual(PresentVoiceTool.describe(question)["can_confirm"] as? Bool, false)
        XCTAssertTrue(PresentVoiceTool.note(for: question).contains("they type their answer on the panel"))
        // A Link that doesn't say there's something to share has nothing to Share.
        XCTAssertEqual(PresentedConfirm(json: ["id": "p3", "title": "Asks", "link": ["id": "l"]])?.canConfirm, false)
        // A Link that can't be read is still a Link's ask, with nothing to Share.
        XCTAssertEqual(PresentedConfirm(json: ["id": "p5", "title": "Asks", "link": "lnk_1"])?.link,
                       PresentedLink(id: "", name: "", share: false))
        XCTAssertNil(PresentedConfirm(json: ["id": "p6", "title": "Send?", "link": NSNull()])?.link)
        XCTAssertNil(PresentedConfirm(json: ["id": "p4", "title": "Send?"])?.link)
        XCTAssertEqual(PresentedConfirm(json: ["id": "p4", "title": "Send?"])?.canConfirm, true)

        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i") { _, _ in
            ["ok": true, "prompts": [["id": "p2", "title": "Laifu's Hermes asks", "preview": "Tent?", "action_label": "Share",
                                      "link": ["id": "lnk_1", "name": "Laifu", "share": false]]]]
        }
        let listed = try XCTUnwrap(sync.prompts.first)
        sync.noteShown(listed, userTurn: UUID())
        var confirmed = false
        let refused = await PresentVoiceTool.run(["action": "confirm", "id": listed.id], sync: sync,
                                                 lastUserTurn: { (UUID(), "yes") }) { _, _ in confirmed = true }
        XCTAssertNotNil(refused["error"])
        XCTAssertFalse(confirmed)
        XCTAssertEqual(sync.prompts.map(\.id), ["p2"])
        // Nothing sends a Share for it, whoever asks.
        sync.answer(listed, outcome: .confirmed, via: .tap)
        XCTAssertEqual(sync.prompts.map(\.id), ["p2"])
        // Say instead answers it with their words.
        var bodies: [[String: Any]] = []
        sync.answer(listed, outcome: .edit, via: .tap, editText: " Yes, it's in the garage. ")
        await sync.sync(dashboard: "host", profile: "default", installationID: "i") { _, body in
            bodies.append(body)
            return ["ok": true, "prompts": []]
        }
        let results = try XCTUnwrap(bodies.last?["results"] as? [[String: Any]])
        XCTAssertEqual(results.first?["edit_text"] as? String, "Yes, it's in the garage.")
        XCTAssertEqual(results.first?["outcome"] as? String, "edit")
    }

    func testMapsOpensWithDirectionsFromALinkOnlyItMade() throws {
        let to = CLLocationCoordinate2D(latitude: 51.5, longitude: -0.12)
        XCTAssertEqual(MapsNavigator.mapsURL(to: to, mode: .walking)?.absoluteString, "maps://?daddr=51.500000,-0.120000&dirflg=w")
        XCTAssertEqual(MapsNavigator.mapsURL(to: to, mode: .cycling)?.absoluteString, "maps://?daddr=51.500000,-0.120000")
        let url = try XCTUnwrap(MapsNavigator.mapsURL(to: to, mode: .driving))
        XCTAssertEqual(MapsNavigator.url(fromNotification: [MapsNavigator.urlKey: url.absoluteString]), url)
        XCTAssertNil(MapsNavigator.url(fromNotification: [MapsNavigator.urlKey: "https://example.com"]))
        XCTAssertNil(MapsNavigator.url(fromNotification: ["aps": [:]]))
    }

    func testOnlyASentNavigateOpensMapsWithoutATap() {
        let sent = #"{"ok": true, "action": "navigate", "status": "sent", "prompt_id": "p1", "to": "Paris"}"#
        XCTAssertEqual(AppState.mapsNavigatePromptID(sent), "p1")
        XCTAssertNil(AppState.mapsNavigatePromptID(#"{"ok": true, "action": "directions", "to": "navigate street"}"#))
        XCTAssertNil(AppState.mapsNavigatePromptID(#"{"ok": false, "action": "navigate", "error": "not_set_up"}"#))
        XCTAssertNil(AppState.mapsNavigatePromptID("navigate"))
        XCTAssertNil(AppState.mapsNavigatePromptID(nil))
    }

    func testAnAnswerSyncedDuringABusyExchangeStillReachesTheHost() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        // The host lists the confirmation until the answer lands; the first
        // three exchanges wait until the test lets them answer.
        var bodies: [[String: Any]] = []
        var held: [CheckedContinuation<Void, Never>] = []
        let exchange: PresentedScreensSync.Request = { _, body in
            bodies.append(body)
            if bodies.count <= 3 { await withCheckedContinuation { held.append($0) } }
            return ["ok": true, "prompts": [["id": "p1", "title": "Send?", "action_label": "Send"]]]
        }
        func waitForExchange(_ count: Int) async {
            while bodies.count < count || held.isEmpty { await Task.yield() }
        }
        // Another trigger while an exchange is on its way: it coalesces.
        func syncAgain() async {
            await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        }

        let first = Task { await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange) }
        await waitForExchange(1)
        await syncAgain() // a tool started
        held.removeFirst().resume()
        await waitForExchange(2)
        await syncAgain() // the tool finished
        held.removeFirst().resume()
        await waitForExchange(3)
        // The user answers while the third exchange is on its way.
        let prompt = try XCTUnwrap(sync.prompts.first)
        sync.answer(prompt, outcome: .confirmed, via: .tap)
        await syncAgain()
        held.removeFirst().resume()
        await first.value

        XCTAssertEqual(bodies.count, 4, "the sync asked for after the answer runs")
        let results = bodies.last?["results"] as? [[String: Any]]
        XCTAssertEqual(results?.first?["id"] as? String, "p1")
        XCTAssertEqual(results?.first?["outcome"] as? String, "confirmed")
    }

    func testAnExpiredConfirmIsntShown() {
        let prompt = PresentedConfirm(id: "p1", title: "Buy it?", preview: "", actionLabel: "Buy",
                                      expiresAt: Date().addingTimeInterval(-1))
        XCTAssertTrue(prompt.isExpired())
    }

    func testHermesCardsAreHandedOnOnceAndNotFromBeforeTheApp() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var handed: [[String]] = []
        sync.onCards = { cards in handed.append(cards.map(\.id)) }
        var cards: [[String: Any]] = [["id": "old", "title": "Before", "markdown": "| a |"]]
        let exchange: PresentedScreensSync.Request = { _, _ in ["ok": true, "prompts": [], "cards": cards] }

        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1", request: exchange)
        XCTAssertEqual(handed, [], "a card from before this app's first exchange was for another conversation")

        cards.append(["id": "new", "title": "Forecast", "markdown": " | Mon | 20 | "])
        cards.append(["id": "empty", "title": "Nothing", "markdown": "  "])
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1", request: exchange)
        await sync.sync(dashboard: "host", profile: "default", installationID: "install-1", request: exchange)
        XCTAssertEqual(handed, [["new"]], "once, and never a card with nothing to show")
        XCTAssertEqual(PresentedCard(json: cards[1]), PresentedCard(id: "new", title: "Forecast", markdown: "| Mon | 20 |"))

        // Another host or profile starts over.
        await sync.sync(dashboard: "host", profile: "bot", installationID: "install-1", request: exchange)
        XCTAssertEqual(handed, [["new"]])
    }

    func testAHermesCardDrawsItsPlacesAndLeavesOutTheirOwnText() throws {
        let map: [String: Any] = ["type": "map", "places": [["name": "Kin Khao", "lat": 37.7853, "lon": -122.4089]]]
        let drawn = try XCTUnwrap(PresentedCard(json: [
            "id": "dinner", "title": "Dinner", "markdown": "- **Kin Khao**", "cards": [map], "fallback": true,
        ]))
        XCTAssertEqual(drawn.cards.count, 1)
        XCTAssertEqual(drawn.markdown, "", "the places' own text would show them twice")

        let written = try XCTUnwrap(PresentedCard(json: [
            "id": "plan", "title": "Plan", "markdown": "| a |", "cards": [map],
        ]))
        XCTAssertEqual(written.markdown, "| a |", "what Hermes wrote shows beside the cards")
        XCTAssertNotEqual(drawn, PresentedCard(id: "dinner", title: "Dinner", markdown: ""), "the cards count")
    }

    func testAComputersAskParsesAndThePhoneSaysItShowsThem() throws {
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "ask-1", "title": "Allow Atlas to control Asuka?", "preview": "Chat: Tidy", "action_label": "Allow",
            "pc": ["computer": "asuka-1", "name": "Asuka", "bot": "Atlas"],
        ]))
        XCTAssertEqual(prompt.computer, PresentedComputer(id: "asuka-1", name: "Asuka", bot: "Atlas"))
        XCTAssertFalse(prompt.isAsk, "no Say instead")
        XCTAssertNil(PresentedConfirm(json: ["id": "p", "title": "T"])?.computer)
        XCTAssertTrue(PresentedScreensSync.features.contains("pc-asks"))
    }

    /// notifier#1748: Run on this computer's ask, kept by Conduit for
    /// desktop, is answered here as on the computer: Allow Once goes as a
    /// confirm for that one action, and only on that ask.
    func testRunOnThisComputersAskTakesAllowOnceAndOnlyItDoes() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var bodies: [[String: Any]] = []
        let listed: [[String: Any]] = [
            ["id": "run-1", "title": "Allow Atlas to work on Asuka?", "action_label": "Allow",
             "pc": ["computer": "asuka-1", "name": "Asuka", "bot": "Atlas", "kind": "run"]],
            ["id": "pc-1", "title": "Allow Atlas to control Asuka?", "action_label": "Allow",
             "pc": ["computer": "asuka-1", "name": "Asuka", "bot": "Atlas"]],
        ]
        let exchange: PresentedScreensSync.Request = { _, body in
            bodies.append(body)
            return ["ok": true, "prompts": bodies.count == 1 ? listed : []]
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let run = try XCTUnwrap(sync.prompts.first { $0.id == "run-1" })
        let control = try XCTUnwrap(sync.prompts.first { $0.id == "pc-1" })
        XCTAssertEqual(run.computer, PresentedComputer(id: "asuka-1", name: "Asuka", bot: "Atlas", run: true))
        XCTAssertEqual(control.computer?.run, false)
        // Control from Hermes has no Allow Once: it stays waiting.
        sync.answer(control, outcome: .allowOnce, via: .tap)
        XCTAssertTrue(sync.prompts.contains { $0.id == "pc-1" })
        sync.answer(run, outcome: .allowOnce, via: .tap)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let results = try XCTUnwrap(bodies.last?["results"] as? [[String: Any]])
        let sent = try XCTUnwrap(results.first { $0["id"] as? String == "run-1" })
        XCTAssertEqual(sent["outcome"] as? String, "confirmed")
        XCTAssertEqual(sent["scope"] as? String, "once")
        XCTAssertNil(results.first { $0["id"] as? String == "pc-1" })
        XCTAssertTrue(PresentedScreensSync.features.contains("run-asks"))
    }

    /// #5338 review: a spoken yes to Run on this computer's ask is Allow
    /// Once, never the chat-wide Allow the button names.
    func testASpokenYesToRunOnThisComputerAllowsOnlyThatAction() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var bodies: [[String: Any]] = []
        let exchange: PresentedScreensSync.Request = { _, body in
            bodies.append(body)
            return ["ok": true, "prompts": bodies.count == 1 ? [[
                "id": "run-2", "title": "Allow Atlas to work on Asuka?", "action_label": "Allow",
                "pc": ["computer": "asuka-1", "name": "Asuka", "bot": "Atlas", "kind": "run"],
            ]] : []]
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        // The call is told a yes allows this one action.
        XCTAssertEqual(PresentVoiceTool.describe(try XCTUnwrap(sync.prompts.first))["action"] as? String, "Allow Once")
        sync.answer(try XCTUnwrap(sync.prompts.first), outcome: .confirmed, via: .voice)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let sent = try XCTUnwrap((bodies.last?["results"] as? [[String: Any]])?.first)
        XCTAssertEqual(sent["outcome"] as? String, "confirmed")
        XCTAssertEqual(sent["scope"] as? String, "once")
        XCTAssertEqual(sent["via"] as? String, "voice")
    }

    func testATapOnRunOnThisComputersPrimaryAllowsTheChat() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var bodies: [[String: Any]] = []
        let exchange: PresentedScreensSync.Request = { _, body in
            bodies.append(body)
            return ["ok": true, "prompts": bodies.count == 1 ? [[
                "id": "run-3", "title": "Allow Atlas to work on Asuka?", "action_label": "Allow",
                "pc": ["computer": "asuka-1", "name": "Asuka", "bot": "Atlas", "kind": "run"],
            ]] : []]
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        sync.answer(try XCTUnwrap(sync.prompts.first), outcome: .confirmed, via: .tap)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange)
        let sent = try XCTUnwrap((bodies.last?["results"] as? [[String: Any]])?.first)
        XCTAssertEqual(sent["outcome"] as? String, "confirmed")
        XCTAssertNil(sent["scope"])
    }

    func testTheOpenChatsComputerIsFoundByAnyIdItGoesBy() {
        let list = PcControlling.all(response: ["controlling": [
            ["computer": "asuka-1", "name": "Asuka", "session": "durable-1", "chat": "Tidy", "used": 1],
            ["computer": "", "session": "x"],
        ]])
        XCTAssertEqual(list.map(\.computer), ["asuka-1"])
        XCTAssertEqual(PcControlling.forChat(list, sessionIDs: ["runtime-1", "durable-1"])?.name, "Asuka")
        XCTAssertNil(PcControlling.forChat(list, sessionIDs: ["other"]))
    }

    /// Issue 3424: a Stop's answer counts only in the chat, dashboard and
    /// turn it was pressed in, and a failed Stop's note stays on its computer.
    func testAStopsAnswerCountsOnlyWhereItWasPressed() {
        let home = UUID()
        let pressed = PcControlling.Moment(chat: "chat-1", dashboard: home, turn: 3, busy: true)
        let land = { (now: PcControlling.Moment, stopped: Bool) in
            PcControlling.stopLanding(stopped: stopped, computer: "asuka-1", pressed: pressed, now: now)
        }
        XCTAssertEqual(land(pressed, true), .hide)
        XCTAssertEqual(land(pressed, false), .failed(computer: "asuka-1"))
        // Another chat opened meanwhile.
        XCTAssertEqual(land(PcControlling.Moment(chat: "chat-2", dashboard: home, turn: 3, busy: true), false), .ignore)
        // The turn ended.
        XCTAssertEqual(land(PcControlling.Moment(chat: "chat-1", dashboard: home, turn: 3, busy: false), false), .ignore)
        // It ended and another started in the same chat.
        XCTAssertEqual(land(PcControlling.Moment(chat: "chat-1", dashboard: home, turn: 4, busy: true), false), .ignore)
        // Another dashboard.
        XCTAssertEqual(land(PcControlling.Moment(chat: "chat-1", dashboard: UUID(), turn: 3, busy: true), true), .ignore)

        let asuka = PcControlling(computer: "asuka-1", name: "Asuka", session: "s", chat: "")
        let gridania = PcControlling(computer: "gridania-1", name: "Gridania", session: "s", chat: "")
        XCTAssertEqual(PcControlling.failedStop("asuka-1", after: asuka), "asuka-1")
        XCTAssertNil(PcControlling.failedStop("asuka-1", after: gridania), "another computer's line doesn't say it")
        XCTAssertNil(PcControlling.failedStop("asuka-1", after: nil))
        XCTAssertNil(PcControlling.failedStop(nil, after: asuka))
    }

    /// #3446 review: a turn counts for its own chat only. Another chat's
    /// turn, or coming back to a chat whose turn still runs, starts none.
    func testOnlyTheOpenChatsOwnTurnStartingCounts() {
        let turn = { (chat: String?, busy: Bool) in PcControlling.ChatTurn(chat: chat, busy: busy) }
        XCTAssertEqual(PcControlling.turnStarts(from: turn("a", false), to: turn("a", true)), 1)
        XCTAssertEqual(PcControlling.turnStarts(from: turn("b", false), to: turn("a", true)), 0, "opening a chat whose turn runs")
        XCTAssertEqual(PcControlling.turnStarts(from: turn("a", true), to: turn("a", true)), 0)
        XCTAssertEqual(PcControlling.turnStarts(from: turn("a", true), to: turn("a", false)), 0)
        XCTAssertEqual(PcControlling.turnStarts(from: turn(nil, false), to: turn(nil, true)), 0)
    }

    /// Every profile's confirmations show whichever bot is on screen
    /// (issue 4547): each profile's exchange replaces only its own, its
    /// answers go back to its own profile, its cards stay off a call on
    /// another, and a call answers only its own bot's.
    func testEveryProfilesConfirmationsShowAndGoBackToTheirOwnProfile() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var handed: [String] = []
        sync.onCards = { cards in handed += cards.map(\.id) }
        var listed: [String: [[String: Any]]] = [
            "default": [["id": "a1", "title": "Send to Mei?", "action_label": "Send"]],
            "code": [["id": "b1", "title": "Push the branch?", "action_label": "Push"]],
        ]
        var sent: [String: [[String: Any]]] = [:]
        var paths: [String] = []
        func exchange(_ profile: String) -> PresentedScreensSync.Request {
            { path, body in
                paths.append(path)
                sent[profile] = body["results"] as? [[String: Any]] ?? []
                return ["ok": true, "prompts": listed[profile] ?? [],
                        "cards": [["id": "card-\(profile)-\(paths.count)", "title": "T", "markdown": "| a |"]]]
            }
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("default"))
        await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                        request: exchange("code"))
        XCTAssertEqual(sync.prompts.map(\.id), ["a1", "b1"], "the other bot's waits beside this one's")
        XCTAssertEqual(sync.prompts.map(\.profile), ["default", "code"])
        XCTAssertTrue(paths.last?.contains("profile=code") == true, "asked of its own profile")

        // The first profile's next exchange leaves the other's alone.
        listed["default"] = []
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("default"))
        XCTAssertEqual(sync.prompts.map(\.id), ["b1"])
        XCTAssertEqual(handed, ["card-default-3"], "only the voice profile's cards, and none from before the app")

        // A call on the main bot neither lists nor answers the other's.
        let listing = await PresentVoiceTool.run(["action": "list"], sync: sync, profile: "default",
                                                 lastUserTurn: { (UUID(), "") }) { _, _ in }
        XCTAssertEqual(listing["confirmations"], "[]")
        var spoken = false
        let refused = await PresentVoiceTool.run(["action": "confirm", "id": "b1"], sync: sync, profile: "default",
                                                 lastUserTurn: { (UUID(), "yes") }) { _, _ in spoken = true }
        XCTAssertNotNil(refused["error"])
        XCTAssertFalse(spoken)

        // A tap answers it, and the answer goes to its own profile.
        let other = try XCTUnwrap(sync.prompts.first)
        sync.answer(other, outcome: .confirmed, via: .tap)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("default"))
        XCTAssertEqual(sent["default"]?.count, 0, "not the profile on screen's")
        listed["code"] = []
        await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                        request: exchange("code"))
        XCTAssertEqual(sent["code"]?.first?["id"] as? String, "b1")
        XCTAssertEqual(sent["code"]?.first?["outcome"] as? String, "confirmed")
    }

    /// #4551's gap: another combined dashboard's confirmations, exchanged
    /// through its kept connection, show beside the screen's, marked with
    /// it; its answer goes back to it alone; its cards are never handed on;
    /// a call never hears it; and it goes once that dashboard isn't kept.
    func testAnotherCombinedDashboardsConfirmationsShowBesideTheScreensAndGoBackToIt() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var handed: [String] = []
        sync.onCards = { cards in handed += cards.map(\.id) }
        let far = UUID()
        var listed: [String: [[String: Any]]] = [
            "host": [["id": "a1", "title": "Send to Mei?", "action_label": "Send"]],
            far.uuidString: [["id": "a1", "title": "Book the table?", "action_label": "Book"]],
        ]
        var sent: [String: [[String: Any]]] = [:]
        func exchange(_ dashboard: String) -> PresentedScreensSync.Request {
            { _, body in
                sent[dashboard] = body["results"] as? [[String: Any]] ?? []
                return ["ok": true, "prompts": listed[dashboard] ?? [],
                        "cards": [["id": "card-\(dashboard)", "title": "T", "markdown": "| a |"]]]
            }
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("host"))
        await sync.sync(dashboard: far.uuidString, profile: "default", installationID: "i", far: far,
                        request: exchange(far.uuidString))
        XCTAssertEqual(sync.prompts.map(\.title), ["Send to Mei?", "Book the table?"], "the far one beside the screen's")
        XCTAssertEqual(sync.prompts.map(\.farDashboard), [nil, far])
        XCTAssertFalse(sync.prompts[0].isSame(as: sync.prompts[1]), "the same id on another dashboard is another")
        XCTAssertNotEqual(sync.prompts[0].panelKey, sync.prompts[1].panelKey)
        XCTAssertEqual(sync.prompts(from: "default").map(\.title), ["Send to Mei?"], "a call hears only the screen's")

        // The screen's next exchange leaves the far one alone, and its cards
        // were never handed on.
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("host"))
        XCTAssertEqual(sync.prompts.count, 2)
        XCTAssertFalse(handed.contains("card-\(far.uuidString)"))

        // A tap on the far one goes back to its own dashboard.
        let farPrompt = try XCTUnwrap(sync.prompts.last)
        sync.answer(farPrompt, outcome: .confirmed, via: .tap)
        XCTAssertEqual(sync.prompts.map(\.title), ["Send to Mei?"])
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("host"))
        XCTAssertEqual(sent["host"]?.count, 0, "not the screen's")
        listed[far.uuidString] = []
        await sync.sync(dashboard: far.uuidString, profile: "default", installationID: "i", far: far,
                        request: exchange(far.uuidString))
        XCTAssertEqual(sent[far.uuidString]?.first?["id"] as? String, "a1")
        XCTAssertEqual(sent[far.uuidString]?.first?["outcome"] as? String, "confirmed")

        // Let go: its confirmations go, the screen's stay.
        listed[far.uuidString] = [["id": "a2", "title": "Again?", "action_label": "Go"]]
        await sync.sync(dashboard: far.uuidString, profile: "default", installationID: "i", far: far,
                        request: exchange(far.uuidString))
        XCTAssertEqual(sync.prompts.count, 2)
        sync.forget(farDashboardsOtherThan: [])
        XCTAssertEqual(sync.prompts.map(\.title), ["Send to Mei?"])
    }

    /// Profiles' exchanges run side by side (issue 4579): two in flight at
    /// once, answered in the other order, each keep their own list and
    /// leave the voice profile's first.
    func testOtherProfilesExchangesOverlapAndEachKeepItsOwn() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        await sync.sync(dashboard: "host", profile: "default", installationID: "i") { _, _ in
            ["ok": true, "prompts": [["id": "a1", "title": "Send to Mei?", "action_label": "Send"]]]
        }
        var gates: [String: CheckedContinuation<Void, Never>] = [:]
        func exchange(_ profile: String, _ id: String) -> PresentedScreensSync.Request {
            { _, _ in
                await withCheckedContinuation { gates[profile] = $0 }
                return ["ok": true, "prompts": [["id": id, "title": "\(profile)?", "action_label": "Go"]]]
            }
        }
        let code = Task { @MainActor in
            await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                            request: exchange("code", "b1"))
        }
        let ops = Task { @MainActor in
            await sync.sync(dashboard: "host", profile: "ops", installationID: "i", takesCards: { false },
                            request: exchange("ops", "c1"))
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while gates.count < 2, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(gates.count, 2, "both asked before either answered")
        gates["ops"]?.resume()
        await ops.value
        gates["code"]?.resume()
        await code.value
        XCTAssertEqual(sync.prompts.map(\.id), ["a1", "c1", "b1"])
        XCTAssertEqual(sync.prompts.map(\.profile), ["default", "ops", "code"])
    }

    /// A profile switch keeps every profile's confirmations; another
    /// dashboard's leave, and so do a profile the dashboard no longer lists.
    func testConfirmationsStayThroughAProfileSwitchButNotAnotherDashboard() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        for profile in ["default", "code"] {
            await sync.sync(dashboard: "host", profile: profile, installationID: "i") { _, _ in
                ["ok": true, "prompts": [["id": "p-\(profile)", "title": "OK?", "action_label": "OK"]]]
            }
        }
        sync.leave(unlessFrom: "host")
        XCTAssertEqual(sync.prompts.map(\.id), ["p-default", "p-code"])
        sync.forget(profilesOtherThan: ["Default"])
        XCTAssertEqual(sync.prompts.map(\.id), ["p-default"])
        sync.leave(unlessFrom: "other-host")
        XCTAssertTrue(sync.prompts.isEmpty)
    }

    /// Another dashboard's exchange for the same profile, asked for while
    /// the first is on its way, runs on its own rather than coalescing into
    /// the one it replaces.
    func testAnotherDashboardsExchangeForTheSameProfileStillRuns() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var held: CheckedContinuation<Void, Never>?
        let first = Task {
            await sync.sync(dashboard: "one", profile: "default", installationID: "i") { _, _ in
                await withCheckedContinuation { held = $0 }
                return ["ok": true, "prompts": [["id": "old", "title": "OK?", "action_label": "OK"]]]
            }
        }
        while held == nil { await Task.yield() }
        await sync.sync(dashboard: "two", profile: "default", installationID: "i") { _, _ in
            ["ok": true, "prompts": [["id": "new", "title": "OK?", "action_label": "OK"]]]
        }
        held?.resume()
        await first.value
        XCTAssertEqual(sync.prompts.map(\.id), ["new"], "the first dashboard's late answer is dropped, the second's shows")
    }

    /// Two bots' confirmations with the same id are two confirmations: each
    /// stays when the other's profile is exchanged, and answering one
    /// answers only it, to its own profile.
    func testTwoBotsConfirmationsWithOneIdStayApart() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var sent: [String: [[String: Any]]] = [:]
        func exchange(_ profile: String, title: String) -> PresentedScreensSync.Request {
            { _, body in
                sent[profile] = body["results"] as? [[String: Any]] ?? []
                return ["ok": true, "prompts": [["id": "x", "title": title, "action_label": "OK"]]]
            }
        }
        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("default", title: "A?"))
        await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                        request: exchange("code", title: "B?"))
        XCTAssertEqual(sync.prompts.map(\.title), ["A?", "B?"])
        XCTAssertNotEqual(sync.prompts[0].panelKey, sync.prompts[1].panelKey)

        let codes = try XCTUnwrap(sync.prompts.last)
        sync.noteShown(codes, userTurn: UUID())
        XCTAssertEqual(sync.userTurnWhenShown.count, 1, "noted for the code bot's alone")
        sync.answer(codes, outcome: .declined, via: .tap)
        XCTAssertEqual(sync.prompts.map(\.title), ["A?"], "the main bot's of the same id stays")

        await sync.sync(dashboard: "host", profile: "default", installationID: "i", request: exchange("default", title: "A?"))
        XCTAssertEqual(sent["default"]?.count, 0)
        await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                        request: exchange("code", title: "B?"))
        XCTAssertEqual(sent["code"]?.first?["outcome"] as? String, "declined")
    }

    /// An exchange whose profile went while it was on its way brings
    /// nothing back.
    func testALateExchangeForAProfileThatWentBringsNothingBack() async throws {
        let suite = "present-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PresentedScreensSync(defaults: defaults)
        var listed = true
        await sync.sync(dashboard: "host", profile: "code", installationID: "i", takesCards: { false },
                        isCurrent: { listed }) { _, _ in
            listed = false
            return ["ok": true, "prompts": [["id": "late", "title": "OK?", "action_label": "OK"]]]
        }
        XCTAssertTrue(sync.prompts.isEmpty)
    }

    /// A push's wake stops waiting for the confirmations' sweep at its
    /// limit, and the sweep carries on.
    func testAPushStopsWaitingForTheSweepAtItsLimit() async {
        var finished = false
        let slow = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            finished = true
        }
        let started = Date()
        await AppState.wait(for: slow, until: started.addingTimeInterval(0.2))
        XCTAssertFalse(finished, "the wait ended before the sweep")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        await slow.value
        XCTAssertTrue(finished)

        let quick = Task { @MainActor in }
        let again = Date()
        await AppState.wait(for: quick, until: again.addingTimeInterval(5))
        XCTAssertLessThan(Date().timeIntervalSince(again), 2, "a finished sweep ends the wait at once")
    }

    /// Classic's spoken yes answers the call's own bot's confirmation, even
    /// when another bot's of the same id is listed ahead of it.
    func testASpokenYesAnswersTheCallsOwnBotsConfirmationOfASharedId() async {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensSpokenYes"), loadSavedConnection: false)
        state.activeProfile = "default"
        for (profile, title) in [("code", "B?"), ("default", "A?")] {
            await state.presentedScreens.sync(dashboard: "host", profile: profile, installationID: "i",
                                              takesCards: { false }) { _, _ in
                ["ok": true, "prompts": [["id": "x", "title": title, "action_label": "OK"]]]
            }
        }
        XCTAssertEqual(state.presentedScreens.prompts.map(\.profile), ["code", "default"])
        XCTAssertEqual(state.spokenApprovalsWaiting().presented.map(\.title), ["A?"])
        let answered = await state.answerWaitingBySpeech("yes")
        XCTAssertTrue(answered)
        XCTAssertEqual(state.presentedScreens.prompts.map(\.title), ["B?"], "the other bot's still waits for a tap")
    }

    /// A yes that came before a reminder's place showed lets a no right
    /// after it answer; typed words in between end that.
    func testTypedWordsEndWhatAYesTooSoonLeftForANo() {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensHeldForPlace"), loadSavedConnection: false)
        state.phoneChangesHeldForPlace = ["c1"]
        state.noteUserWordsSent(spoken: true)
        XCTAssertEqual(state.spokenApprovalsWaiting().heldForPlace, ["c1"], "the yes itself going to Hermes")
        state.noteUserWordsSent()
        XCTAssertEqual(state.spokenApprovalsWaiting().heldForPlace, [])
    }

    /// GPT-Live's spoken answer (issue 4605) takes only the call's own
    /// confirmation that is the panel in front, the one thing waiting, and
    /// never from the turn already under way when it showed.
    func testGPTLiveSpeechAnswersOnlyTheFrontPanelFromATurnAfterIt() async throws {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensGPTLiveSpeech"), loadSavedConnection: false)
        state.activeProfile = "default"
        for (profile, title) in [("code", "B?"), ("default", "A?")] {
            await state.presentedScreens.sync(dashboard: "host", profile: profile, installationID: "i",
                                              takesCards: { false }) { _, _ in
                ["ok": true, "prompts": [["id": "x", "title": title, "action_label": "OK"]]]
            }
        }
        // Another bot's panel shows in front: the call's yes takes nothing.
        XCTAssertNil(state.presentedConfirmForCallSpeech())
        let own = try XCTUnwrap(state.presentedScreens.prompts.first { $0.title == "A?" })
        XCTAssertNil(state.answerPresentedConfirmBySpeech(own, outcome: .confirmed, turnEntries: [UUID()]))

        // Alone in front, it's taken, but not from the turn noted as it showed.
        state.presentedScreens.answer(state.presentedScreens.prompts[0], outcome: .declined, via: .tap)
        let front = try XCTUnwrap(state.presentedConfirmForCallSpeech())
        XCTAssertEqual(front.title, "A?")
        let during = UUID()
        state.presentedScreens.noteShown(front, userTurn: during)
        XCTAssertNil(state.answerPresentedConfirmBySpeech(front, outcome: .confirmed, turnEntries: [during]))
        // A turn the model's words split: the panel showed during its later piece.
        XCTAssertNil(state.answerPresentedConfirmBySpeech(front, outcome: .confirmed, turnEntries: [UUID(), during]))
        XCTAssertEqual(state.answerPresentedConfirmBySpeech(front, outcome: .confirmed, turnEntries: [UUID()]), true)
        XCTAssertTrue(state.presentedScreens.prompts.isEmpty)
        // Gone (answered): false, and the tap stands.
        XCTAssertEqual(state.answerPresentedConfirmBySpeech(front, outcome: .declined, turnEntries: [UUID()]), false)
    }

    /// A confirmation already on screen as a call begins is told to its
    /// model as the call starts, so a yes doesn't answer a panel the model
    /// never named (issue 4682): GPT-Live, which answers from the user's
    /// words, has it in its briefing, before its opening; the other live
    /// modes get the note a panel shown during the call gets. Another bot's
    /// waits on its panel for a tap and isn't told.
    func testConfirmationsWaitingFromBeforeTheCallAreToldAsItStarts() async {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensBeforeCall"), loadSavedConnection: false)
        state.activeProfile = "default"
        for (profile, title) in [("code", "Their draft?"), ("default", "Delete the draft?")] {
            await state.presentedScreens.sync(dashboard: "host", profile: profile, installationID: "i",
                                              takesCards: { false }) { _, _ in
                ["ok": true, "prompts": [["id": "x", "title": title, "action_label": "Delete"]]]
            }
        }
        let supervisor = state.voiceBackgroundJobSupervisor
        func told() -> [String] { supervisor.pendingChatContext.filter { $0.contains("confirmation on the user's screen") } }

        supervisor.hostToolsMode = .gptLive
        supervisor.hostTools = [PresentVoiceTool.tool]
        let gptWatch = state.watchPresentedConfirms(for: .gptLive)
        XCTAssertTrue(told().isEmpty, "GPT-Live has them in its briefing, not at its first pause")
        let briefing = state.gptLiveBriefing()
        XCTAssertTrue(briefing.contains("Delete the draft?"))
        XCTAssertTrue(briefing.contains("Conduit hears their answer"), "GPT-Live's own wording")
        XCTAssertFalse(briefing.contains("Their draft?"))
        gptWatch.cancel()
        supervisor.hostTools = []
        XCTAssertEqual(state.livePresentedConfirmsInstructions(mode: .gptLive), "", "a call that takes no confirmations")

        supervisor.hostToolsMode = .geminiLive
        let watch = state.watchPresentedConfirms(for: .geminiLive)
        defer { watch.cancel() }
        XCTAssertEqual(told().count, 1)
        XCTAssertTrue(told().first?.contains("Delete the draft?") == true)
        XCTAssertTrue(told().first?.contains("with confirm or decline and its id") == true)
        XCTAssertFalse(told().contains { $0.contains("Their draft?") })
    }

    /// A call running on another dashboard hears, lists and answers none of
    /// the one on screen's confirmations, even of a profile named the same.
    func testACallOnAnotherDashboardTakesNoneOfThisOnesConfirmations() async {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensOffScreenCall"), loadSavedConnection: false)
        state.activeProfile = "default"
        await state.presentedScreens.sync(dashboard: "host", profile: "default", installationID: "i",
                                          takesCards: { false }) { _, _ in
            ["ok": true, "prompts": [["id": "x", "title": "A?", "action_label": "OK"]]]
        }
        XCTAssertEqual(state.presentedConfirmsForCall.map(\.id), ["x"], "a call here takes it")

        state.liveCallProfile = "default"
        state.liveCallDashboardID = UUID()
        state.minimisedLiveVoice = .gptLive
        XCTAssertNotNil(state.callDashboardOffScreen)
        XCTAssertTrue(state.presentedConfirmsForCall.isEmpty)
        XCTAssertTrue(state.spokenApprovalsWaiting().presented.isEmpty)
        XCTAssertFalse(state.presentedConfirmAnswersAloud(state.presentedScreens.prompts[0]))
        let listing = await state.callPresentVoiceTool(["action": "list"])
        XCTAssertEqual(listing["confirmations"], "[]")
        let refused = await state.callPresentVoiceTool(["action": "confirm", "id": "x"])
        XCTAssertNotNil(refused["error"])
        XCTAssertEqual(state.presentedScreens.prompts.map(\.id), ["x"], "still waits for a tap")
        state.minimisedLiveVoice = nil
    }

    /// The Go confirmation a chat expects is its own bot's, not another's
    /// listed first under the same id.
    func testTheExpectedMapsConfirmationIsTheChatsOwnBots() throws {
        var code = try XCTUnwrap(PresentedConfirm(json: ["id": "x", "title": "Go?", "maps": ["to": "Paris"]]))
        code.profile = "code"
        var main = try XCTUnwrap(PresentedConfirm(json: ["id": "x", "title": "Go?", "maps": ["to": "Rome"]]))
        main.profile = "default"
        let plain = try XCTUnwrap(PresentedConfirm(json: ["id": "y", "title": "Send?", "action_label": "Send"]))
        XCTAssertEqual(AppState.expectedMapsPrompt(in: [code, main], id: "x", profile: "Default")?.maps?.to, "Rome")
        XCTAssertNil(AppState.expectedMapsPrompt(in: [code], id: "x", profile: "default"))
        XCTAssertNil(AppState.expectedMapsPrompt(in: [plain], id: "y", profile: ""), "only a Go confirmation")
    }

    /// A Bot Chat's conduit_present and conduit_maps are its bot's: the
    /// expected Go confirmation keeps that profile, not the workspace's.
    func testABotChatsMapsOpenExpectsItsBotsConfirmation() {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensBotChatMaps"), loadSavedConnection: false)
        state.activeProfile = "default"
        XCTAssertEqual(state.presentedConfirmChatProfile, "default")
        state.botChatSessionProfiles["bot-chat"] = "code"
        state.activeSessionId = "bot-chat"
        XCTAssertEqual(state.presentedConfirmChatProfile, "code")
        state.noteMapsNavigateExpected("p1")
        XCTAssertEqual(state.mapsNavigateExpected?.promptID, "p1")
        XCTAssertEqual(state.mapsNavigateExpected?.profile, "code")
    }
}

/// A confirmed Go's directions look near the user only while they share their
/// location, read again once the position is in (issue 5404). The settings and
/// positions are made up: nothing of the phone's is read, changed or opened.
extension AppStateVoiceCapabilityTests {
    private func goSharing(talking: Bool = true, background: Bool = false, pausedUntil: Date? = nil) -> LocationSharedConfig {
        var config = LocationSharedConfig()
        config.settings.talking = talking
        config.settings.background = background
        config.settings.pausedUntil = pausedUntil
        return config
    }

    private struct GoOpening {
        let place: MapsPlaceRef
        let mode: MapsRequest.Mode
        let latitude: Double?
    }

    /// One confirmed Go to "the nearest Boots": how many positions it asked
    /// for, and each Maps opening's place, mode and search hint. `meanwhile`
    /// is what the user changes while the position is on its way.
    private func go(
        sharing: LocationSharedConfig, meanwhile: (inout LocationSharedConfig) -> Void = { _ in }
    ) async throws -> (fixes: Int, opened: [GoOpening]) {
        let state = AppState(defaults: makeScratchDefaults("PresentedScreensGoMaps"), loadSavedConnection: false)
        let prompt = try XCTUnwrap(PresentedConfirm(json: [
            "id": "go", "title": "Go?", "maps": ["to": "the nearest Boots", "mode": "walking"],
        ]))
        var config = sharing
        var fixes = 0
        var opened: [GoOpening] = []
        await state.openPresentedMaps(prompt, sharing: { config }, fix: {
            fixes += 1
            await Task.yield()
            meanwhile(&config)
            return CLLocation(latitude: 10.5, longitude: 20.5)
        }, open: { place, mode, _, hint in
            opened.append(GoOpening(place: place, mode: mode, latitude: hint?.latitude))
            return .opened("Boots")
        })
        XCTAssertNil(state.errorMessage)
        return (fixes, opened)
    }

    func testAGoWhoseLocationIsPausedDuringTheWaitOpensWithoutIt() async throws {
        let went = try await go(sharing: goSharing()) { $0.settings.pausedUntil = .distantFuture }
        XCTAssertEqual(went.fixes, 1)
        XCTAssertEqual(went.opened.count, 1, "the directions they confirmed still open")
        XCTAssertEqual(went.opened.first?.place, .text("the nearest Boots"))
        XCTAssertEqual(went.opened.first?.mode, .walking)
        XCTAssertNil(try XCTUnwrap(went.opened.first).latitude, "paused while the position was on its way")
    }

    func testAGoWhoseLocationIsTurnedOffDuringTheWaitOpensWithoutIt() async throws {
        let talking = try await go(sharing: goSharing()) { $0.settings.talking = false }
        XCTAssertEqual(talking.opened.count, 1)
        XCTAssertNil(try XCTUnwrap(talking.opened.first).latitude)
        let background = try await go(sharing: goSharing(talking: false, background: true)) { $0.settings.background = false }
        XCTAssertEqual(background.opened.count, 1)
        XCTAssertNil(try XCTUnwrap(background.opened.first).latitude)
    }

    func testAGoWhileLocationIsSharedStillLooksNearTheUser() async throws {
        let unchanged = try await go(sharing: goSharing())
        XCTAssertEqual(unchanged.fixes, 1)
        XCTAssertEqual(unchanged.opened.map(\.latitude), [10.5])
        // One of the two ways of sharing turned off leaves the other on.
        let other = try await go(sharing: goSharing(background: true)) { $0.settings.talking = false }
        XCTAssertEqual(other.opened.map(\.latitude), [10.5])
        // A pause whose time has passed is no pause.
        let over = try await go(sharing: goSharing(pausedUntil: Date(timeIntervalSinceNow: -60)))
        XCTAssertEqual(over.opened.map(\.latitude), [10.5])
    }

    func testAGoWhileLocationIsOffOrPausedAsksForNoPosition() async throws {
        for sharing in [goSharing(talking: false), goSharing(pausedUntil: .distantFuture)] {
            let went = try await go(sharing: sharing)
            XCTAssertEqual(went.fixes, 0)
            XCTAssertEqual(went.opened.count, 1)
            XCTAssertNil(try XCTUnwrap(went.opened.first).latitude)
        }
    }
}

/// `syncPresentedScreens`' own schedule, through AppState and a held bridge
/// (issue 4591): the voice profile's exchange first and alone, then the
/// other profiles at most `presentedScreensAtOnce` at a time; none starts
/// after the deadline; a dashboard switch leaves the queued ones unasked.
extension AppStateVoiceCapabilityTests {
    private func presentedScheduleApp(
        profiles: [String]
    ) throws -> (AppState, HeldDashboardRequests) {
        let suite = "present-schedule-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [PresentedScreensSync.capability]))
        appState.connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.activeProfile = "default"
        appState.profiles = profiles
        let held = HeldDashboardRequests(baseURL: "https://one.example")
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.dashboardTicketBridge = held.bridge
        return (appState, held)
    }

    /// The profile an exchange asked: the default profile's path has no query.
    private func exchangedProfile(_ sent: HeldDashboardRequests.Sent) -> String {
        let items = URLComponents(string: "https://x/?\(sent.query ?? "")")?.queryItems ?? []
        return items.first { $0.name == "profile" }?.value ?? "default"
    }

    private static let noPrompts: [String: Any] = ["ok": true, "prompts": [[String: Any]]()]

    /// Long enough for a sixth exchange to start if the schedule let it.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    func testEveryProfilesExchangeGoesVoiceFirstThenFourAtATime() async throws {
        let others = ["a", "b", "c", "d", "e", "f"]
        let (appState, held) = try presentedScheduleApp(profiles: ["default"] + others)
        XCTAssertEqual(AppState.presentedScreensAtOnce, 4)

        let sweep = Task { await appState.syncPresentedScreens(everyProfile: true) }
        try await held.waitForRequests(1)
        try await settle()
        XCTAssertEqual(held.sent.map(exchangedProfile), ["default"], "the voice profile's goes alone")

        try await held.answer(Self.noPrompts)
        try await held.waitForRequests(5)
        try await settle()
        // Each request waits on its own cookie lookup first, so the four
        // can arrive in any order.
        XCTAssertEqual(held.sent.first.map(exchangedProfile), "default")
        XCTAssertEqual(Set(held.sent.dropFirst().map(exchangedProfile)), ["a", "b", "c", "d"], "then four at once")

        try await held.answer(Self.noPrompts)
        try await held.waitForRequests(6)
        try await settle()
        XCTAssertEqual(held.sent.count, 6, "a fifth only once one of the four ended")

        for _ in 0..<5 { try await held.answer(Self.noPrompts) }
        await sweep.value
        XCTAssertEqual(held.sent.first.map(exchangedProfile), "default")
        XCTAssertEqual(held.sent.map(exchangedProfile).sorted(), (["default"] + others).sorted(), "each profile asked once")
    }

    func testNoProfilesExchangeStartsAfterThePushWakesDeadline() async throws {
        let (appState, held) = try presentedScheduleApp(profiles: ["default", "a", "b", "c", "d", "e"])
        // Long enough that all five start before it, on a loaded runner too.
        let deadline = Date().addingTimeInterval(8)
        let sweep = Task { await appState.syncPresentedScreens(everyProfile: true, deadline: deadline) }
        try await held.waitForRequests(1)
        try await held.answer(Self.noPrompts)
        try await held.waitForRequests(5)

        // The deadline passes with all four running: the fifth never starts.
        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.2))
        for _ in 0..<4 { try await held.answer(Self.noPrompts) }
        await sweep.value
        XCTAssertEqual(held.sent.first.map(exchangedProfile), "default")
        XCTAssertEqual(Set(held.sent.dropFirst().map(exchangedProfile)), ["a", "b", "c", "d"])
        XCTAssertEqual(held.sent.count, 5)
    }

    func testADashboardSwitchLeavesTheQueuedExchangesUnasked() async throws {
        let (appState, held) = try presentedScheduleApp(profiles: ["default", "a", "b", "c", "d", "e"])
        let other = HeldDashboardRequests(baseURL: "https://two.example")
        addTeardownBlock { @MainActor in other.shutdown() }
        let sweep = Task { await appState.syncPresentedScreens(everyProfile: true) }
        try await held.waitForRequests(1)
        try await held.answer(Self.noPrompts)
        try await held.waitForRequests(5)

        // Another dashboard while four run and one waits its turn.
        appState.dashboardTicketBridge = other.bridge
        for _ in 0..<4 { try await held.answer(Self.noPrompts) }
        await sweep.value
        XCTAssertEqual(held.sent.count, 5, "the queued profile isn't asked of the dashboard left")
        XCTAssertTrue(other.sent.isEmpty, "nor of the new one: they aren't its profiles")
    }
}

/// A tapped confirmation shows its panel, never a voice call (issue 5409):
/// on the iPhone, and on the Watch, where opening Conduit can start one.
extension AppStateVoiceCapabilityTests {
    /// A confirmation's push and a call's, as the relay sends them
    /// (notificationFor in the notifier's relay/src/server.mjs).
    private static let confirmPush: [AnyHashable: Any] = {
        let conduit: [String: Any] = ["type": "phone.changes", "profile": "code", "profile_name": "Atlas",
                                      "dashboard_id": "5F1C2A7E-0000-4000-8000-000000000001"]
        return ["aps": ["alert": ["title": "Send to Mei?", "subtitle": "Atlas", "body": "Running late"],
                        "category": "PHONE_CHANGE"] as [String: Any],
                "body": ["conduit": conduit], "conduit": conduit]
    }()
    private static let callPush: [String: Any] = [
        "type": "call.requested", "session_id": "st-1", "profile": "code",
        "call": ["id": "watch-12345", "kind": "done", "title": "Deploy", "session_ids": ["st-1"]] as [String: Any],
    ]

    func testAConfirmationsPushIsNoCallAndOpensNoChat() {
        let sealed: [AnyHashable: Any] = ["conduit": ["type": "phone.changes", "e2e": 1] as [String: Any],
                                          "body": ["conduit": ["type": "phone.changes", "e2e": 1] as [String: Any]]]
        for push in [Self.confirmPush, sealed] {
            XCTAssertTrue(AppState.isPhoneChangesPush(push), "The tap goes to the confirmations")
            let target = PushNotificationService.parseNotificationTarget(
                from: push, records: [], knownGatewayIDs: [], keysProvisioned: false)
            XCTAssertNil(target, "Nothing for a chat's or a call's route")
            XCTAssertNil(HermesCallNotifications.localTarget(from: push))
        }
    }

    func testATappedConfirmationReplacesACallTapStillWaitingToOpen() throws {
        let service = PushNotificationService(retryDelay: .zero)
        let call = try XCTUnwrap(PushNotificationService.parseNotificationTarget(
            from: ["body": ["conduit": Self.callPush], "conduit": Self.callPush],
            records: [], knownGatewayIDs: [], keysProvisioned: false))
        XCTAssertNotNil(call.call)

        // Tapped with Hermes out of reach: it waits, with nothing else tapped.
        service.routeAnsweredHermesCall(call)
        service.notificationRouteAwaitsConnection(call)
        XCTAssertEqual(service.pendingTarget, call)

        // The call was answered on its ring: it isn't an old tap.
        service.standDownWaitingCallTap(isAnswered: { $0 == call })
        XCTAssertEqual(service.pendingTarget, call, "An answered call goes on")

        service.standDownWaitingCallTap(isAnswered: { _ in false })
        XCTAssertNil(service.pendingTarget, "No voice call once Hermes is back")
    }

    func testATappedConfirmationLeavesAChatStillWaitingToOpen() {
        let service = PushNotificationService(retryDelay: .zero)
        let chat = ConduitNotificationTarget(profile: "code", sessionId: "st-2", type: "response.ready")
        service.routeChatLink(chat)
        service.standDownWaitingCallTap(isAnswered: { _ in false })
        XCTAssertEqual(service.pendingTarget, chat)
        XCTAssertFalse(HermesNativeCalls.shared.isAnswered(chat))
    }

    func testOnlyACallsNotificationAsksTheWatchForACall() {
        let tapped = "com.apple.UNNotificationDefaultActionIdentifier"
        XCTAssertEqual(WatchCallOnOpen.callCategories,
                       [HermesCallNotifications.categoryIdentifier, HermesCallNotifications.missedCategoryIdentifier])
        for category in WatchCallOnOpen.callCategories {
            XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: category, action: tapped), .call)
            XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: category, action: HermesCallNotifications.talkActionIdentifier), .call)
        }
        XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: HermesCallNotifications.missedCategoryIdentifier,
                                           action: HermesCallNotifications.openChatActionIdentifier), .onPhone)
        for category in ["PHONE_CHANGE", "", ChatReplyNotifications.categoryIdentifier, ApprovalNotifications.categoryIdentifier] {
            XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: category, action: tapped), .onPhone, category)
        }
        XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: ApprovalNotifications.categoryIdentifier,
                                           action: ApprovalNotifications.reviewActionIdentifier), .onPhone)
        XCTAssertEqual(WatchCallOnOpen.tap(identifier: "probe", category: ChatReplyNotifications.categoryIdentifier,
                                           action: ChatReplyNotifications.replyActionIdentifier), .reply)
    }

    func testAMissedCallConduitCouldntReadStillAsksTheWatchForACall() {
        let request = HermesCallNotifications.unreadableMissedCallRequest()
        XCTAssertEqual(request.identifier, WatchCallOnOpen.unreadableMissedCall)
        XCTAssertEqual(WatchCallOnOpen.tap(identifier: request.identifier, category: request.content.categoryIdentifier,
                                           action: "com.apple.UNNotificationDefaultActionIdentifier"), .call)
    }

    func testOpeningTheWatchAppFromANotificationStartsNoCall() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Launched by the tap, which is told first.
        var cold = WatchCallOnOpen()
        XCTAssertFalse(cold.notificationTapped(at: now))
        XCTAssertFalse(cold.becameActive(at: now.addingTimeInterval(3)))

        // Back from the background, the tap told first; the next open by
        // hand calls again.
        cold.resignedActive(toBackground: true)
        XCTAssertFalse(cold.notificationTapped(at: now.addingTimeInterval(100)))
        XCTAssertFalse(cold.becameActive(at: now.addingTimeInterval(101)))
        cold.resignedActive(toBackground: true)
        XCTAssertTrue(cold.becameActive(at: now.addingTimeInterval(200)))

        // The tap told just after the open: the call it started ends, once.
        var late = WatchCallOnOpen()
        XCTAssertTrue(late.becameActive(at: now))
        late.startedCall(at: now)
        XCTAssertTrue(late.notificationTapped(at: now.addingTimeInterval(0.5)))
        XCTAssertFalse(late.notificationTapped(at: now.addingTimeInterval(1)))
    }

    func testAWatchNotificationTapLeavesOtherCallsAlone() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Opened by hand: a call, and a wrist raise starts no other.
        var open = WatchCallOnOpen()
        XCTAssertTrue(open.becameActive(at: now))
        open.startedCall(at: now)
        open.resignedActive(toBackground: false)
        XCTAssertFalse(open.becameActive(at: now.addingTimeInterval(1)))
        // A tap during that call, minutes in, doesn't end it.
        XCTAssertFalse(open.notificationTapped(at: now.addingTimeInterval(120)))
        // Nor one the user started, or answered, themselves.
        var asked = WatchCallOnOpen()
        XCTAssertTrue(asked.becameActive(at: now))
        asked.startedCall(at: now)
        asked.forgetStartedCall()
        XCTAssertFalse(asked.notificationTapped(at: now.addingTimeInterval(1)))
        // Nor one still on from an earlier open, after the crown and back.
        for toBackground in [true, false] {
            var reopened = WatchCallOnOpen()
            XCTAssertTrue(reopened.becameActive(at: now))
            reopened.startedCall(at: now)
            reopened.resignedActive(toBackground: toBackground)
            _ = reopened.becameActive(at: now.addingTimeInterval(2))
            XCTAssertFalse(reopened.notificationTapped(at: now.addingTimeInterval(3)))
        }
        // A tap that never brought the app up doesn't hold back a later open.
        var stale = WatchCallOnOpen()
        XCTAssertFalse(stale.notificationTapped(at: now))
        XCTAssertTrue(stale.becameActive(at: now.addingTimeInterval(WatchCallOnOpen.tapLifetime + 1)))
    }
}
