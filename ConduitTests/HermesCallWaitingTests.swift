//
//  HermesCallWaitingTests.swift
//  Conduit
//
//  A call from Hermes about a question or an approval
//  (designs/hermes-call-clarify.md): the model is briefed with the choices
//  and what Hermes wrote, a spoken pick maps to the choice a tap would
//  send, and the Apple Watch answers through the host (WatchCallAnswer).
//  Written as an extension of an existing suite: the CI test planner
//  times suites, not their tests.
//

import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    private func environmentQuestion(multiSelect: Bool = false) -> HermesCallWaiting.Question {
        HermesCallWaiting.Question(
            id: "q0",
            text: "Which environment?",
            choices: [
                .init(label: "staging (Recommended)", value: "staging (Recommended)"),
                .init(label: "prod", value: "prod"),
                .init(label: "a fresh sandbox", value: "a fresh sandbox"),
            ],
            multiSelect: multiSelect
        )
    }

    func testACallFromHermesIsBriefedWithTheChoicesAndWhatHermesWrote() {
        let waiting = HermesCallWaiting(
            item: .questions([environmentQuestion(), HermesCallWaiting.Question(id: "q1", text: "Anything else?", choices: [], multiSelect: false)]),
            leadUp: "The deploy is ready. I need to know where it goes."
        )
        let opening = HermesCallOpening(kind: .question, title: nil, result: nil, reason: "Which environment?")
        let block = opening.instructionBlock(delegation: false, waiting: waiting)
        XCTAssertTrue(block.contains("Question 1 (they pick one): Which environment?\n1. staging (Recommended)\n2. prod"))
        XCTAssertTrue(block.contains("(No choices: they answer in their own words.)"))
        XCTAssertTrue(block.contains("<hermes_wrote_before_asking>\nThe deploy is ready."))
        XCTAssertTrue(block.contains("call answer_question with the number of their choice"))
        XCTAssertTrue(block.contains("Before I choose:"))
        XCTAssertTrue(opening.instructionBlock(delegation: true, waiting: waiting).contains("delegate \"Answer:\" followed by the number"))
    }

    func testASpokenPickSendsWhatATapWould() {
        let question = environmentQuestion()
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "the recommended one", question: question), "staging (Recommended)")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "the second one", question: question), "prod")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "option 3", question: question), "a fresh sandbox")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "Prod", question: question), "prod")
        XCTAssertEqual(HermesCallWaiting.answerLabel(for: "two", question: question), "prod")
        // Words that point at no single choice go to Hermes as they are.
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "not the recommended one", question: question), "not the recommended one")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "1 and 2", question: question), "1 and 2")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "7", question: question), "7")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "Before I choose: what does prod change?", question: question),
                       "Before I choose: what does prod change?")
        // "The one" names no choice by itself ("the one that's cheaper").
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "the one", question: question), "the one")
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "one and three", choices: environmentQuestion(multiSelect: true).choices, multiSelect: true), [0, 2])
    }

    func testGPTLiveQuestionAnswerRequiresOneClearChoice() {
        let question = environmentQuestion()
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "the staging environment", question: question), "staging (Recommended)")
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "option two", question: question), "prod")
        XCTAssertNil(HermesCallWaiting.gptLiveAnswerValue(for: "maybe staging or prod", question: question))
        XCTAssertNil(HermesCallWaiting.gptLiveAnswerValue(for: "whatever you recommend", question: question), "Recommendation language is not a pick unless it names the marked choice")
        XCTAssertNil(HermesCallWaiting.gptLiveAnswerValue(for: "seven", question: question))
    }

    /// Issue 3975: a label inside a longer one said isn't picked too, and a
    /// label with "Recommended" in its words is picked by name.
    func testALongerLabelAndARecommendedNamedLabelPickOnlyThemselves() {
        let regions = HermesCallWaiting.Question(
            id: "q0", text: "Which regions?",
            choices: [.init(label: "Production", value: "Production"), .init(label: "Production East", value: "Production East"),
                      .init(label: "Staging", value: "Staging")],
            multiSelect: true
        )
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "Production East, please", choices: regions.choices, multiSelect: true), [1])
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "production and staging", choices: regions.choices, multiSelect: true), [0, 2])
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "Production East and Production", choices: regions.choices, multiSelect: true), [0, 1])
        let overlapping = [HermesCallWaiting.Choice(label: "Production", value: "Production"),
                           .init(label: "Production East", value: "Production East"),
                           .init(label: "East Production", value: "East Production")]
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "Production East Production please", choices: overlapping, multiSelect: true), [1, 2])
        let bare = [HermesCallWaiting.Choice(label: "Defaults (Recommended)", value: "Defaults (Recommended)"),
                    .init(label: "Recommended", value: "Recommended")]
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "the recommended one", choices: bare, multiSelect: false), [0])
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "Recommended please", choices: bare, multiSelect: false), [1])
        // Issue 3993: "option" asks for the marked choice, and naming words
        // say the label by name.
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "the recommended option", choices: bare, multiSelect: false), [0])
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "the one called Recommended", choices: bare, multiSelect: false), [1])
        XCTAssertEqual(HermesCallWaiting.pickedChoices(in: "the option named recommended", choices: bare, multiSelect: false), [1])
        // GPT-Live takes the same phrases, and still not a vague one.
        let bareQuestion = HermesCallWaiting.Question(id: "q0", text: "Which?", choices: bare, multiSelect: false)
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "the recommended option", question: bareQuestion), bare[0].value)
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "the one called Recommended", question: bareQuestion), "Recommended")
        XCTAssertNil(HermesCallWaiting.gptLiveAnswerValue(for: "whatever you recommend", question: bareQuestion))
        let short = HermesCallWaiting.Question(
            id: "q2", text: "Which?",
            choices: [.init(label: "UK", value: "UK"), .init(label: "Option", value: "Option")],
            multiSelect: false
        )
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "the option named UK", question: short), "UK")
        XCTAssertEqual(HermesCallWaiting.answerLabel(for: "the option named UK", question: short), "UK", "the confirmation names what was sent")
        let markerOnly = HermesCallWaiting.Question(
            id: "q3", text: "Which?",
            choices: [.init(label: "(Recommended)", value: "marked"), .init(label: "Other", value: "Other")],
            multiSelect: false
        )
        XCTAssertNil(HermesCallWaiting.gptLiveAnswerValue(for: "the one called", question: markerOnly), "a bare naming phrase names nothing")
        let presets = HermesCallWaiting.Question(
            id: "q1", text: "Which preset?",
            choices: [.init(label: "Defaults (Recommended)", value: "Defaults (Recommended)"),
                      .init(label: "Recommended settings", value: "Recommended settings")],
            multiSelect: false
        )
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "Recommended settings", question: presets), "Recommended settings")
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "recommended settings please", question: presets), "Recommended settings")
        XCTAssertEqual(HermesCallWaiting.gptLiveAnswerValue(for: "the recommended one", question: presets), "Defaults (Recommended)")
    }

    func testSkipLeavesBlankOnlyAQuestionThatMayGoBlank() {
        // Any question Hermes named by its id may go blank, as its card's
        // Skip leaves it (#3080); a legacy card's, whose id is made up here,
        // may not, and its words go as they are.
        let choices = [ClarifyChoice(label: "staging", value: "staging"), ClarifyChoice(label: "prod", value: "prod")]
        let named = HermesCallWaiting(clarify: ClarifyActivity(requestId: "r1", questions: [ClarifyQuestion(id: "environment", question: "Which?", choices: choices)]))
        let legacy = HermesCallWaiting(clarify: ClarifyActivity(requestId: "r2", questions: [ClarifyQuestion(id: "q-local", question: "Which?", choices: choices, isSyntheticID: true)]))
        XCTAssertEqual(named?.openQuestion?.mayLeaveBlank, true)
        XCTAssertEqual(legacy?.openQuestion?.mayLeaveBlank, false)
        var question = environmentQuestion()
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "skip", question: question), "skip", "One that may not go blank takes the words as they are")
        XCTAssertFalse(HermesCallWaiting.spokenQuestion(question).contains("skip"))
        question.mayLeaveBlank = true
        XCTAssertNil(HermesCallWaiting.answerValue(for: "Skip it, please", question: question))
        XCTAssertEqual(HermesCallWaiting.answerLabel(for: "skip", question: question), HermesCallWaiting.skippedLabel)
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "prod", question: question), "prod")
        let pass = HermesCallWaiting.Question(
            id: "q1", text: "Your kind of escape?",
            choices: [.init(label: "Beach", value: "Beach"), .init(label: "Pass", value: "Pass")],
            multiSelect: false, mayLeaveBlank: true
        )
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "pass", question: pass), "Pass", "A choice named whole is picked first")
        XCTAssertNil(HermesCallWaiting.answerValue(for: "I'll pass", question: pass), "Only named whole")
        let cushion = HermesCallWaiting.Question(
            id: "q2", text: "Which cushion?",
            choices: [.init(label: "Blank", value: "Blank"), .init(label: "Striped", value: "Striped")],
            multiSelect: false, mayLeaveBlank: true
        )
        XCTAssertNil(HermesCallWaiting.answerValue(for: "leave it blank", question: cushion), "Not the choice inside the words")
        XCTAssertEqual(HermesCallWaiting.answerLabel(for: "leave it blank", question: cushion), HermesCallWaiting.skippedLabel)
        XCTAssertEqual(HermesCallWaiting.answerValue(for: "the blank one", question: cushion), "Blank")

        XCTAssertTrue(HermesCallWaiting(item: .questions([question])).block.contains(HermesCallWaiting.mayLeaveBlankNote))
        XCTAssertEqual(WatchCallAnswer.mayLeaveBlankNote, HermesCallWaiting.mayLeaveBlankNote, "One note on the phone and the Watch")
        XCTAssertTrue(HermesCallWaiting.spokenQuestion(question).hasSuffix(" Or say skip to leave it blank."))
        let next = WatchCallAnswer.result(body: [
            "ok": true, "status": "answered", "question": 1, "answer": "left blank", "skipped": true,
            "next": ["number": 2, "question": "Total budget?", "choices": [String](), "may_leave_blank": true],
        ])
        XCTAssertTrue(next["message"]?.contains("Total budget?\n(No choices: they answer in their own words.)\n" + WatchCallAnswer.mayLeaveBlankNote) == true)
    }

    /// The same words as the plugin's test_call_waiting.py SKIPS and
    /// NOT_SKIPS: a Watch call's words are read there, the phone's here.
    func testSkipIsReadTheSameWayAsThePlugin() {
        let skips = [
            "skip", "Skip it.", "skip this one, please", "I'll pass", "leave it blank", "Leave that empty",
            "go ahead and skip it please", "Überspringen", "lass es leer", "ich passe", "sáltala", "déjalo en blanco",
            "je passe", "laisse-le vide", "lewati saja", "biarkan kosong", "salta questa domanda", "lascialo in bianco",
            "pomiń to pytanie", "pode pular", "deixa em branco", "Пропусти этот вопрос", "оставь пустым", "bunu atla",
            "boş bırak", "スキップ", "スキップでお願いします", "飛ばしてください", "空欄のままでお願いします", "跳过",
            "这个问题跳过吧", "留空", "스킵해 주세요", "비워 두세요", "이건 패스할게요", "skip to the next question",
            "Skip to the next one.", "überspringen, nächste Frage", "salta a la siguiente pregunta", "passons à la suivante",
            "lewati, lanjut ke berikutnya", "salta alla prossima domanda", "pomiń, następne pytanie", "pula pra próxima",
            "пропусти, следующий вопрос", "atla, sonraki soru", "スキップして次の質問へ", "跳过，下一题", "跳過，下一個",
            "건너뛰어, 다음 질문으로", "다음으로 넘어가",
        ]
        let notSkips = [
            "", "Toronto", "not sure yet", "next week", "don't skip it", "skip the hotel", "skip?", "blanco", "leer",
            "go ahead and skip it now please", "nicht überspringen", "no lo saltes", "不要跳过", "跳过吗", "スキップしないで",
            "건너뛰지 마세요", "the next one", "next question", "nächste Woche", "la siguiente", "次の質問", "下一个", "다음",
        ]
        for words in skips {
            XCTAssertTrue(HermesCallWaiting.isSkip(words), words)
        }
        for words in notSkips {
            XCTAssertFalse(HermesCallWaiting.isSkip(words), words)
        }
    }

    func testTheHostsCopyBriefsAWatchCallThatCanAnswer() throws {
        let waiting = try XCTUnwrap(HermesCallWaiting(host: [
            "kind": "question",
            "questions": [
                ["number": 1, "question": "Which environment?", "choices": ["staging (Recommended)", "prod"], "multi_select": false, "answered": true],
                ["number": 2, "question": "Which tests?", "choices": ["unit", "ui"], "multi_select": true, "answered": false],
            ],
        ]))
        XCTAssertEqual(waiting.openQuestion?.text, "Which tests?")
        XCTAssertNil(HermesCallWaiting(host: ["kind": "question", "questions": [["question": "Done?", "answered": true]]]))
        XCTAssertNil(HermesCallWaiting(host: ["kind": "approval", "description": "Deploy", "answered": true]))
        let approval = try XCTUnwrap(HermesCallWaiting(host: ["kind": "approval", "description": "Delete the cache", "command": "rm -rf build"]))
        XCTAssertTrue(approval.block.contains("Command: rm -rf build\nWhy: Delete the cache"))
        // Classic and the Watch's Local Live say it and ask for a yes or no.
        let approvalCall = HermesCallOpening(kind: .approval, title: nil, result: nil, reason: "Delete the cache")
        XCTAssertTrue(approvalCall.spokenBrief(waiting: approval).hasSuffix("Delete the cache. Say yes to allow it once, or no."))
        // The bot that called introduces itself by its name (issue 2540).
        XCTAssertEqual(approvalCall.spokenBrief(waiting: approval, name: "Cortana"),
                       "Hi, it's Cortana. Cortana needs your OK to go ahead: Delete the cache. Say yes to allow it once, or no.")
        XCTAssertTrue(approvalCall.spokenBrief(waiting: nil).hasPrefix("Hi, it's Hermes. Hermes needs your OK."))
        XCTAssertTrue(HermesCallOpening(kind: .question, title: nil, result: nil, reason: "Which tests?")
            .spokenBrief(waiting: waiting, name: "Cortana").hasPrefix("Hi, it's Cortana. Cortana has a question for you.\nCortana asks: Which tests?"))
        XCTAssertEqual(LocalLiveTurnRunner.needsInputLine(name: "Cortana"), "Cortana needs your answer in the chat before it can go on.")
        XCTAssertEqual(LocalLiveTurnRunner.needsInputLine, "Hermes needs your answer in the chat before it can go on.")
        // Not the job's "… to go on" key, whose translations name a job.
        UserDefaults.standard.set("it", forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: AppLanguageStore.defaultsKey) }
        XCTAssertTrue(approvalCall.spokenBrief(waiting: approval, name: "Cortana")
            .hasPrefix("Ciao, sono Cortana. Cortana ha bisogno del tuo OK per continuare: "))
        UserDefaults.standard.removeObject(forKey: AppLanguageStore.defaultsKey)

        let opening = HermesCallOpening(kind: .question, title: nil, result: nil, reason: "Which tests?", sessionIDs: ["st-1"])
        let watch = opening.instructionBlock(delegation: false, canAnswer: true, waiting: waiting)
        XCTAssertTrue(watch.contains("call answer_question"))
        XCTAssertFalse(watch.contains("on their iPhone"))
        XCTAssertEqual(opening.watchOpeningTurn(canAnswer: true), opening.openingTurn)
        XCTAssertEqual(opening.watchOpeningTurn(canAnswer: false), opening.watchOpeningTurn)
        let declared = GeminiLiveToolBridge.watchDeclarations(webSearch: false, memoryRecall: false, answers: .question).map(\.name)
        XCTAssertTrue(declared.contains("answer_question"))
        XCTAssertFalse(GeminiLiveToolBridge.watchDeclarations(webSearch: false, memoryRecall: false).map(\.name).contains("answer_question"))
    }

    func testTheWatchSendsTheAnswerAndReadsTheNextQuestion() {
        XCTAssertTrue(WatchCallAnswer.answersCall("answer_question", jobApprovalsWaiting: true))
        XCTAssertTrue(WatchCallAnswer.answersCall("answer_approval", jobApprovalsWaiting: false))
        XCTAssertFalse(WatchCallAnswer.answersCall("answer_approval", jobApprovalsWaiting: true), "A job's approval on the Watch")
        XCTAssertEqual(WatchCallAnswer.arguments(name: "answer_question", arguments: ["answer": " 2 "])?["answer"] as? String, "2")
        XCTAssertNil(WatchCallAnswer.arguments(name: "answer_approval", arguments: ["choice": "always"]))

        let next = WatchCallAnswer.result(body: [
            "ok": true, "status": "answered", "question": 1, "answer": "staging",
            "next": ["number": 2, "question": "Which tests?", "choices": ["unit", "ui"], "multi_select": true],
        ])
        XCTAssertEqual(next["choice"], "staging")
        XCTAssertTrue(next["message"]?.contains("Question (they may pick several): Which tests?\n1. unit\n2. ui") == true)
        XCTAssertEqual(WatchCallAnswer.result(body: ["ok": true, "status": "answered", "choice": "deny"])["status"], "denied")
        XCTAssertNotNil(WatchCallAnswer.result(body: ["ok": true, "status": "refused", "message": "Too long"])["error"])
        XCTAssertEqual(WatchCallAnswer.result(body: ["ok": true, "status": "not_waiting"])["status"], "not_pending")
        // An approval Hermes didn't take (plugin 0.70.1) is never read as approved.
        let missed = WatchCallAnswer.result(body: ["ok": true, "status": "too_late",
                                                   "message": "It didn't go through: nothing was approved."])
        XCTAssertEqual(missed["status"], "not_pending")
        XCTAssertEqual(missed["message"], "It didn't go through: nothing was approved.")
        let failed = WatchCallAnswer.result(body: ["ok": true, "status": "failed", "message": "It didn't go through."])
        XCTAssertEqual(failed["status"], "failed")
        XCTAssertTrue(failed["message"]?.hasPrefix("It didn't go through.") == true)
        let unconfirmed = WatchCallAnswer.result(body: ["ok": true, "status": "unconfirmed"])
        XCTAssertEqual(unconfirmed["status"], "unconfirmed")
        XCTAssertFalse(unconfirmed["message"]?.contains("didn't go through") ?? true, "not known to have failed")
        XCTAssertNotNil(WatchCallAnswer.result(body: ["ok": false, "detail": "choice must be once or deny"])["error"])

        XCTAssertEqual(WatchCallAnswer.asksFirstLead, HermesCallWaiting.asksFirstLead, "One lead on the phone and the Watch")
        XCTAssertEqual(WatchCallAnswer.delegatedArguments("Answer: 2", userWords: "", approves: false)?["answer"] as? String, "2")
        XCTAssertEqual(WatchCallAnswer.delegatedArguments("Answer:", userWords: "the second one", approves: false)?["answer"] as? String, "the second one")
        XCTAssertNil(WatchCallAnswer.delegatedArguments("Approve: run it", userWords: "yes", approves: false), "The user taps approvals on the Watch")
        XCTAssertEqual(WatchCallAnswer.delegatedArguments("Approve: run it", userWords: "yes", approves: true)?["choice"] as? String, "once")
        XCTAssertNil(WatchCallAnswer.delegatedArguments("Deny: not now", userWords: "no", approves: false), "Nor denies them")
        XCTAssertNil(WatchCallAnswer.delegatedArguments("Check the weather", userWords: "", approves: false))
        // An unmarked delegation's words go as the answer first; the host
        // taking none (an approval, every question answered) leaves it work.
        XCTAssertTrue(WatchCallAnswer.tookAnswer(body: ["ok": true, "status": "answered", "question": 1, "answer": "Google TV"]))
        XCTAssertFalse(WatchCallAnswer.tookAnswer(body: ["ok": true, "status": "answered", "message": "Every question is answered already."]))
        XCTAssertFalse(WatchCallAnswer.tookAnswer(body: ["ok": true, "status": "not_waiting"]))
        XCTAssertFalse(WatchCallAnswer.tookAnswer(body: ["ok": false, "status": 400, "detail": "choice must be once or deny"]))
    }

    /// Issue 3332: where the Watch's GPT-Live sends a delegation that marks
    /// nothing, and what its answer_call probe leads to.
    func testAnUnmarkedWatchDelegationProbesTheCallThenStartsWork() {
        // On a call that answers Hermes, the user's words go as the answer first.
        XCTAssertEqual(WatchCallAnswer.unmarkedRoute(ownWords: "", userWords: " Google TV ", granted: true, canRun: true),
                       .probe("Google TV"))
        // "New job:" is separate work, never the answer.
        XCTAssertEqual(WatchCallAnswer.unmarkedRoute(ownWords: "New job: check the weather", userWords: "Google TV", granted: true, canRun: true),
                       .newJob("check the weather"))
        // No answer_call on the grant, none left to run, or nothing said: work.
        XCTAssertEqual(WatchCallAnswer.unmarkedRoute(ownWords: "", userWords: "Google TV", granted: false, canRun: false), .newWork)
        XCTAssertEqual(WatchCallAnswer.unmarkedRoute(ownWords: "", userWords: "Google TV", granted: true, canRun: false), .newWork)
        XCTAssertEqual(WatchCallAnswer.unmarkedRoute(ownWords: "check the weather", userWords: "  ", granted: true, canRun: true), .newWork)

        // The host took the answer: its reply goes back.
        let taken: [String: Any] = ["ok": true, "status": "answered", "question": 1, "answer": "Google TV"]
        XCTAssertEqual(WatchCallAnswer.probeResult(.answered(taken)), .reply(WatchCallAnswer.delegatedReply(body: taken)))
        // It took none (an approval waits, or every question is answered):
        // new work, the probe's grant call left out of the job's budget.
        XCTAssertEqual(WatchCallAnswer.probeResult(.answered(["ok": true, "status": "not_waiting"])), .newWork(spent: 1))
        // The probe never left the Watch (too large, seal failed, grant
        // gone): new work, as before the probe, with no call spent.
        XCTAssertEqual(WatchCallAnswer.probeResult(.unavailable(reason: "tooLarge", grantGone: false, sent: false)), .newWork(spent: 0))
        // One that went out with no answer may have been taken: not work.
        XCTAssertEqual(WatchCallAnswer.probeResult(.unavailable(reason: "relay 502", grantGone: false, sent: true)),
                       .reply(WatchCallAnswer.unavailableReply))
        XCTAssertEqual(WatchCallAnswer.probeResult(.timedOut), .reply(WatchCallAnswer.timedOutReply))
    }
}
