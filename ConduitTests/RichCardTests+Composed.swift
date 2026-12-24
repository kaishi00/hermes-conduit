//
//  RichCardTests+Composed.swift
//  ConduitTests
//
//  Composed cards, buttons on any card and taps (Cards Hermes shows in
//  docs/FEATURE_MAP.md, issue 1946): the card as the views read it, the
//  rules both sides share beyond the vectors, and what a live model is
//  offered. An extension of an existing class, so the test planner needs no
//  new entry.
//

import Combine
import JavaScriptCore
import SwiftUI
import WebKit
import XCTest
@testable import Conduit

extension AppStateVoiceCapabilityTests {
    private var emailCard: [String: Any] {
        [
            "type": "composed", "title": "Email to Mei", "live": "email-mei",
            "sections": [
                ["items": [["kind": "badge", "text": "Not sent", "tone": "warning"]]],
                ["layout": "row", "more": true, "items": [
                    ["kind": "field", "id": "to", "input": "text", "label": "To", "value": "mei@example.com"],
                    ["kind": "field", "id": "when", "input": "choice", "options": ["Now", "Tonight"], "value": "tonight"],
                    ["kind": "button", "label": "Open Gmail", "action": "open", "target": "https://mail.google.com/"],
                ]],
            ],
            "actions": [
                ["label": "Send", "action": "tap", "id": "send", "style": "primary", "confirm": "Send to Mei?"],
                ["label": "Discard", "action": "tap", "id": "discard", "style": "destructive"],
            ],
        ]
    }

    func testAComposedCardReadsItsSectionsFieldsAndButtons() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [emailCard], schema: schema).first)
        XCTAssertEqual(card.kind, .composed)
        XCTAssertEqual(card.sections.count, 2)
        XCTAssertTrue(card.sections[1].row && card.sections[1].more)
        let field = try XCTUnwrap(card.sections[1].elements[1].field)
        XCTAssertEqual(field.input, .choice)
        XCTAssertEqual(field.value, "Tonight", "a choice keeps the option as written")
        XCTAssertEqual(card.sections[1].elements[2].button?.openURL, URL(string: "https://mail.google.com/"))
        XCTAssertEqual(card.actions.map(\.id), ["send", "discard"])
        XCTAssertEqual(card.actions.first?.confirm, "Send to Mei?")
        XCTAssertFalse(card.normalizedJSON.isEmpty, "a tap sends the card back as the chat holds it")
    }

    /// An interactive card (schema 8, notifier #1763) as the views read it:
    /// its new inputs, run buttons and sections nested in earlier ones, each
    /// element and section keeping its place for the card's code.
    func testAnInteractiveCardReadsItsInputsRunButtonsAndNestedSections() throws {
        let card = try XCTUnwrap(RichCard(normalized: [
            "type": "composed", "title": "Recipe",
            "state": [["name": "servings", "number": 2]],
            "code": "function more(s) { return { servings: s.servings + 1 } }",
            "sections": [
                ["id": "top", "layout": "tabs", "items": []],
                ["in": "top", "label": "Amounts", "layout": "grid", "columns": 3, "items": [
                    ["kind": "nothing-drawn"],
                    ["kind": "field", "id": "servings", "input": "stepper", "min": 0.05, "step": 0.1],
                    ["kind": "field", "id": "scale", "input": "slider"],
                    ["kind": "field", "id": "unit", "input": "segmented", "options": ["g", "oz"]],
                ]],
                ["in": "nowhere", "items": [["kind": "button", "label": "More", "action": "run", "on": "more"]]],
            ],
            "actions": [["label": "Again", "action": "run", "on": "more"], ["label": "Broken", "action": "run"]],
        ], id: 0))
        XCTAssertTrue(card.runsCode)
        XCTAssertEqual(card.actions.map(\.label), ["Again"], "a run button names the function it calls")
        XCTAssertEqual(card.actions.first?.on, "more")
        XCTAssertEqual(card.sections.map(\.place), [0, 1, 2])
        let amounts = card.sections[1]
        XCTAssertEqual(amounts.layout, .grid)
        XCTAssertEqual(amounts.columns, 3)
        XCTAssertEqual(amounts.label, "Amounts")
        XCTAssertEqual(amounts.elements.map(\.place), [1, 2, 3], "an element keeps its place past one not drawn")
        let tree = RichSection.tree(card.sections)
        XCTAssertEqual(tree.map(\.section.place), [0, 2], "an in naming no earlier section sits at the top")
        XCTAssertEqual(tree.first?.inside.map(\.section.place), [1])

        let stepper = try XCTUnwrap(amounts.elements[0].field)
        XCTAssertEqual(stepper.input, .stepper)
        XCTAssertEqual(stepper.startingValue, "0.05")
        XCTAssertEqual(RichField.written(stepper.stepped(0.05, up: true)), "0.15", "rounded to the step's and min's decimals")
        XCTAssertEqual(RichField.written(stepper.stepped(0.25, up: false)), "0.15")
        let slider = try XCTUnwrap(amounts.elements[1].field)
        XCTAssertEqual(slider.startingValue, "0")
        XCTAssertEqual(slider.sliderRange(40), 0...100, "to 100 with no max, as on desktop")
        XCTAssertEqual(slider.sliderRange(140), 0...140, "or to its value past that")
        XCTAssertEqual(slider.number("not a number"), 0, "a value that isn't a number starts again")
        XCTAssertEqual(amounts.elements[2].field?.options, ["g", "oz"])
        XCTAssertEqual(RichField.decimals(1e-7), 7)
        XCTAssertEqual(RichField.decimals(2), 0)
        XCTAssertEqual(RichField.written(1e-7), "0.0000001", "plain digits, as the host's number shape takes them")
        XCTAssertEqual(RichField.written(-2.5), "-2.5")
        XCTAssertEqual(card.actions.first?.place, 0)
        let dropped = try XCTUnwrap(RichCard(normalized: [
            "type": "composed", "code": "function more() {}",
            "sections": [["items": [
                ["kind": "field", "id": "low", "input": "slider", "value": "-20"],
                ["kind": "field", "id": "high", "input": "stepper", "max": 5, "value": "9"],
            ]]],
            "actions": [["label": "Broken", "action": "run"], ["label": "More", "action": "run", "on": "more"]],
        ], id: 0))
        XCTAssertEqual(dropped.actions.map(\.place), [1], "a run button keeps its place past one dropped")
        XCTAssertEqual(dropped.sections[0].elements.compactMap(\.field).map(\.startingValue), ["0", "5"],
                       "a slider or stepper starts within its ends")
    }

    func testAnyCardCarriesButtons() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "callout", "callout": ["text": "Your vet visit is due."],
            "actions": [["label": "Call", "action": "open", "target": "tel:+14155550100"],
                        ["label": "Bad", "action": "open", "target": "javascript:alert(1)"]],
        ]], schema: schema).first)
        XCTAssertEqual(card.actions.map(\.label), ["Call"])
        let reset = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "callout", "callout": ["text": "Hi"],
            "actions": [["label": "/reset", "action": "tap", "id": "r"], ["label": "Go", "action": "tap", "id": "g"]],
        ]], schema: schema).first)
        XCTAssertEqual(reset.actions.map(\.label), ["Go"], "a tap sends its label, so it must be a plain message")
    }

    @MainActor
    func testFieldValuesAreKeptForACardDrawnAgain() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "composed", "title": "Kept", "sections": [["items": [
                ["kind": "field", "id": "note", "input": "text"]]]],
        ]], schema: schema).first)
        let memory = RichCardFieldMemory()
        let chat = RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: "a")
        XCTAssertNil(memory.kept(card: card, chat: chat))
        memory.keep(card: card, chat: chat, values: ["note": "typed"], open: true)
        XCTAssertEqual(memory.kept(card: card, chat: chat)?.values, ["note": "typed"])
        XCTAssertEqual(memory.kept(card: card, chat: chat)?.open, true)
        XCTAssertNil(memory.kept(card: card, chat: RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: "b")),
                     "the same card in another chat starts on its own")
        XCTAssertNil(memory.kept(card: card, chat: RichCardActionContext.chat(dashboard: "d", profile: "q", sessionID: "a")),
                     "or on another profile")
        memory.keep(card: card, chat: nil, values: ["note": "saved copy"], open: true)
        XCTAssertNil(memory.kept(card: card, chat: nil), "outside a chat nothing is kept")
        // The least recently kept card goes past the cap; the one typed in stays.
        for index in 0..<RichCardFieldMemory.maxCards {
            memory.keep(card: card, chat: "other-\(index)", values: [:], open: false)
            if index == RichCardFieldMemory.maxCards / 2 {
                memory.keep(card: card, chat: chat, values: ["note": "again"], open: true)
            }
        }
        XCTAssertEqual(memory.kept(card: card, chat: chat)?.values, ["note": "again"])
        XCTAssertNil(memory.kept(card: card, chat: "other-0"))
    }

    @MainActor
    func testATapShowsSentOnlyInItsOwnChat() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [emailCard], schema: schema).first)
        let memory = RichCardTapMemory()
        let mine = RichCardTapMemory.key(card: card, button: "send", chat: "p\u{1F}a")
        let other = RichCardTapMemory.key(card: card, button: "send", chat: "p\u{1F}b")
        memory.set(mine, .sent)
        XCTAssertEqual(memory.state(mine), .sent)
        XCTAssertNil(memory.state(other))
        memory.set(other, .sending)
        memory.set(other, nil)
        XCTAssertEqual(memory.state(mine), .sent, "another chat's failed tap leaves this one's alone")
    }

    @MainActor
    func testATapAndTypedValuesFollowTheChatToItsDurableId() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [emailCard], schema: schema).first)
        let runtime = "d\u{1F}p\u{1F}runtime-a", durable = "d\u{1F}p\u{1F}stored-a", other = "d\u{1F}p\u{1F}stored-b"
        let same: @MainActor (String, String) -> Bool = { lhs, rhs in
            lhs == rhs || Set([lhs, rhs]) == Set([runtime, durable])
        }
        let taps = RichCardTapMemory()
        taps.set(RichCardTapMemory.key(card: card, button: "send", chat: runtime), .sending)
        XCTAssertEqual(taps.state(card: card, button: "send", chat: durable, sameChat: same), .sending,
                       "a tap on its way keeps its spinner, and holds its button, once the chat gets its durable id")
        XCTAssertNil(taps.state(card: card, button: "send", chat: durable), "only through the chat's own test")
        XCTAssertNil(taps.state(card: card, button: "send", chat: other, sameChat: same))
        taps.set(RichCardTapMemory.key(card: card, button: "send", chat: runtime), .sent)
        XCTAssertEqual(taps.state(card: card, button: "send", chat: durable, sameChat: same), .sent)

        let fields = RichCardFieldMemory()
        fields.keep(card: card, chat: runtime, values: ["note": "typed"], open: true, sameChat: same)
        XCTAssertEqual(fields.kept(card: card, chat: durable, sameChat: same)?.values, ["note": "typed"],
                       "a card drawn again after the id changed, off screen meanwhile, keeps what was typed")
        XCTAssertNil(fields.kept(card: card, chat: other, sameChat: same))
        fields.keep(card: card, chat: durable, values: ["note": "more"], open: true, sameChat: same)
        XCTAssertEqual(fields.kept(card: card, chat: runtime, sameChat: same)?.values, ["note": "more"],
                       "one entry for the chat, not one per id")
    }

    func testANumberFieldTakesOnlyANumberInRange() throws {
        let field = try XCTUnwrap(RichField(json: ["id": "seats", "input": "number", "min": 1, "max": 8]))
        XCTAssertEqual(field.numberText("3"), "3")
        XCTAssertEqual(field.numberText("3,5"), "3.5", "a comma keypad's decimal point")
        XCTAssertEqual(field.numberText(""), "")
        XCTAssertNil(field.numberText("12"))
        XCTAssertNil(field.numberText("0"))
        XCTAssertNil(field.numberText("two"))
        XCTAssertEqual(field.numberRange, "1 – 8")
        XCTAssertEqual(try XCTUnwrap(RichField(json: ["id": "n", "input": "number"])).numberRange, "123")
    }

    func testATapsMessageGoesOnlyToItsChatWithNoDraft() {
        let tapped = RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: "s1")!
        func may(open: String? = "d\u{1F}p\u{1F}s1", enabled: Bool = true, draft: String = "") -> Bool {
            RichCardActionContext.mayFollowUp(tappedIn: tapped, openChat: open, composerIsEnabled: enabled, draft: draft)
        }
        XCTAssertTrue(may())
        XCTAssertTrue(may(draft: "  \n"))
        XCTAssertFalse(may(open: RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: "other")),
                       "the user switched chats while the tap was on its way, even to one sharing a runtime id")
        XCTAssertFalse(may(open: RichCardActionContext.chat(dashboard: "d", profile: "q", sessionID: "s1")))
        XCTAssertFalse(may(open: nil))
        XCTAssertFalse(may(enabled: false))
        XCTAssertFalse(may(draft: "typed meanwhile"))
        XCTAssertFalse(RichCardActionContext.mayFollowUp(tappedIn: tapped, openChat: tapped, composerIsEnabled: true,
                                                         draft: "", stagedAttachments: true),
                       "a photo staged meanwhile would go along with the message")
        XCTAssertNil(RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: ""))
    }

    func testAFieldWhosePlaceholderAsksForASecretIsDropped() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "composed", "title": "Notes", "sections": [["items": [
                ["kind": "field", "id": "notes", "input": "text", "placeholder": "Paste your API key"],
                ["kind": "field", "id": "topic", "input": "text", "placeholder": "What it's about"],
            ]]],
        ]], schema: schema).first)
        XCTAssertEqual(card.sections[0].elements.compactMap { $0.field?.id }, ["topic"])
    }

    func testFieldsNeverAskForSecrets() {
        for name in ["password", "Your Passcode", "api_key", "apiKey", "OTP", "PIN", "card-cvv", "One time code",
                     "auth token", "client_secret", "SSH private key", "Recovery key", "Verification code", "license_key",
                     "Passphrase", "TOTP", "Master key", "App credentials",
                     "2FA code", "Two-factor code", "Login code", "パスワード", "Passwort", "Contraseña",
                     "Mot de passe", "Пароль", "Kata sandi", "비밀번호를 입력", "인증 코드", "密码", "Access code",
                     "Unlock code", "Security key", "Bestätigungscode", "Código de verificación",
                     "Code de vérification", "Kode verifikasi", "Doğrulama kodu", "Код подтверждения",
                     "Pincode", "pin_code", "MFA code", "mfaCode", "PIN码", "输入PIN", "OTP認証", "ＰＩＮコード", "ＭＦＡ"] {
            XCTAssertTrue(RichCardSchema.namesSecret(name), name)
        }
        for name in ["Spin class", "Subject", "Opinion", "Pinned note", "to", "Topic", "Key dates", "Zip code", "メモ",
                     "Betreff", "Тема", "Spinning クラス", "Comfort level", "Spin code",
                     "Hairpin code", "ＳＰＩＮ"] {
            XCTAssertFalse(RichCardSchema.namesSecret(name), name)
        }
    }

    func testOpenButtonsOpenOnlySafeLinks() {
        XCTAssertTrue(RichCardSchema.isOpenable("https://a.test/x"))
        XCTAssertTrue(RichCardSchema.isOpenable("MAPS:?q=Vet"))
        XCTAssertTrue(RichCardSchema.isOpenable("calshow:1234"))
        XCTAssertFalse(RichCardSchema.isOpenable("http://a.test/x"), "https only on the web")
        XCTAssertFalse(RichCardSchema.isOpenable("javascript:alert(1)"))
        XCTAssertFalse(RichCardSchema.isOpenable("https://a.test/a b"))
        XCTAssertFalse(RichCardSchema.isOpenable("https://a.test/\"x"))
    }

    func testATapsMessageNamesTheButtonAndTheCard() {
        XCTAssertEqual(RichCardActionContext.message(label: "Send", title: "Email to Mei"), "Send · Email to Mei")
        XCTAssertEqual(RichCardActionContext.message(label: "Do it", title: nil), "Do it")
        XCTAssertEqual(RichCardActionContext.message(label: "Open", title: "@notes.md"), "Open",
                       "a title that would make the message a file reference stays out")
        XCTAssertEqual(RichCardActionContext.tapPath(profile: "work"),
                       "/api/plugins/conduit_push/boards/taps?profile=work")
        XCTAssertEqual(RichCardActionContext.dropPath(profile: "work", id: "ab12"),
                       "/api/plugins/conduit_push/boards/taps?profile=work&id=ab12")
    }

    func testALiveModelsButtonsOpenAndCopyOnly() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let parameter = schema.liveToolParameter(description: "Cards")
        let card = try XCTUnwrap(parameter["items"] as? [String: Any])
        let properties = try XCTUnwrap(card["properties"] as? [String: Any])
        let actions = try XCTUnwrap(properties["actions"] as? [String: Any])
        let button = try XCTUnwrap((actions["items"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual((button["action"] as? [String: Any])?["enum"] as? [String], ["open", "copy"])
        let sections = try XCTUnwrap(properties["sections"] as? [String: Any])
        let section = try XCTUnwrap((sections["items"] as? [String: Any])?["properties"] as? [String: Any])
        let element = try XCTUnwrap(((section["items"] as? [String: Any])?["items"] as? [String: Any])?["properties"]
            as? [String: Any])
        let kinds = (element["kind"] as? [String: Any])?["enum"] as? [String] ?? []
        XCTAssertFalse(kinds.isEmpty)
        let words = try XCTUnwrap(((section["items"] as? [String: Any])?["items"] as? [String: Any])?["description"] as? String)
        for kind in ["field", "chart", "table"] {
            XCTAssertFalse(kinds.contains(kind), kind)
            XCTAssertFalse(words.contains(kind), kind)
        }
        for kind in kinds { XCTAssertTrue(words.contains(kind + ": "), kind) }
        XCTAssertEqual((element["action"] as? [String: Any])?["enum"] as? [String], ["open", "copy"])
        // Interactive cards' parts never reach a live model (#4990).
        XCTAssertNil(properties["state"])
        XCTAssertNil(properties["code"])
        for key in ["id", "in", "columns", "label"] { XCTAssertNil(section[key], key) }
        XCTAssertEqual((section["layout"] as? [String: Any])?["enum"] as? [String], ["column", "row"])
        for key in ["step", "on", "bind"] { XCTAssertNil(element[key], key) }
        XCTAssertNil(button["on"])
        XCTAssertNil(button["bind"])
    }

    @MainActor
    func testATapShowsAsSentUntilTheHoldPasses() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let card = try XCTUnwrap(RichCard.cards(raw: [emailCard], schema: schema).first)
        let memory = RichCardTapMemory()
        let key = RichCardTapMemory.key(card: card, button: "send", chat: "p\u{1F}a")
        memory.set(key, .sent)
        XCTAssertEqual(memory.state(key), .sent)
        XCTAssertNil(memory.state(key, now: Date().addingTimeInterval(RichCardTapMemory.holdSeconds + 1)))
        memory.set(key, nil)
        XCTAssertNil(memory.state(key))
        memory.set(key, .sending)
        XCTAssertEqual(memory.state(key, now: Date().addingTimeInterval(RichCardTapMemory.holdSeconds + 1)), .sending,
                       "a slow tap keeps its spinner until it's answered")
    }

    func testAChatValueReadsBackItsParts() throws {
        let chat = try XCTUnwrap(RichCardActionContext.chat(dashboard: "d", profile: "p", sessionID: "s\u{1F}x"))
        let parts = try XCTUnwrap(RichCardActionContext.parts(chat))
        XCTAssertEqual(parts.dashboard, "d")
        XCTAssertEqual(parts.profile, "p")
        XCTAssertEqual(parts.sessionID, "s\u{1F}x")
        XCTAssertNil(RichCardActionContext.parts("d\u{1F}p"))
    }

    @MainActor
    func testRepliesBackFromAStagedPhotoStartTheirTapGuardAgain() {
        let store = PredictiveStore()
        store.stagedAttachmentsChanged(true)
        let removed = Date()
        store.stagedAttachmentsChanged(false)
        XCTAssertTrue(store.tapIsGuarded(now: removed), "a tap meant for the photo's row doesn't send a reply")
        XCTAssertFalse(store.tapIsGuarded(now: removed.addingTimeInterval(Predictive.tapGuard + 0.1)))
    }

    func testAnUnsetDateFieldStartsWithNoDay() throws {
        let field = try XCTUnwrap(RichField(json: ["id": "day", "input": "date"]))
        XCTAssertEqual(field.startingValue, "", "a tap never sends a day the user didn't pick")
        XCTAssertNil(RichFieldDates.date(field.startingValue))
        XCTAssertEqual(try XCTUnwrap(RichField(json: ["id": "day", "input": "date", "value": "2026-11-08"])).startingValue,
                       "2026-11-08")
    }

    func testADateFieldKeepsOnlyARealDay() {
        for (value, real) in [("2026-02-31", false), ("2026-02-29", false), ("2028-02-29", true), ("2100-02-29", false),
                              ("2000-02-29", true), ("2026-13-01", false), ("0000-01-01", false),
                              ("2026-11-08T24:00", false), ("2026-11-08T23:59", true), ("2026-04-31T09:00", false),
                              ("Friday", false)] {
            XCTAssertEqual(RichCardSchema.isRealDate(value), real, value)
        }
    }

    @MainActor
    func testAStagedPhotoKeepsTheComposerFromEmpty() {
        let store = PredictiveStore()
        XCTAssertTrue(store.isEmpty)
        store.stagedAttachmentsChanged(true)
        XCTAssertFalse(store.isEmpty, "a card's send would take the photo along")
        store.forgetAll()
        XCTAssertFalse(store.isEmpty, "sign-out leaves what the composer has staged to the composer")
        store.stagedAttachmentsChanged(false)
        store.draftChanged("hi")
        XCTAssertFalse(store.isEmpty)
        store.forgetAll()
        XCTAssertTrue(store.isEmpty)
    }

    /// Issue 2150: a card's buttons follow only whether the composer is
    /// empty, which publishes once per change, not per keystroke.
    @MainActor
    func testComposerEmptinessPublishesOnlyWhenItChanges() {
        let store = PredictiveStore()
        var published = 0
        let watch = store.emptiness.objectWillChange.sink { published += 1 }
        defer { watch.cancel() }
        XCTAssertTrue(store.emptiness.isEmpty)
        store.draftChanged("h")
        store.draftChanged("hi")
        store.draftChanged("hi there")
        XCTAssertFalse(store.emptiness.isEmpty)
        XCTAssertEqual(published, 1, "typing on doesn't redraw the buttons")
        store.stagedAttachmentsChanged(true)
        XCTAssertEqual(published, 1, "still not empty")
        store.draftChanged("  ")
        store.stagedAttachmentsChanged(false)
        XCTAssertTrue(store.emptiness.isEmpty, "only spaces left, nothing staged")
        XCTAssertEqual(published, 2)
        XCTAssertEqual(store.emptiness.isEmpty, store.isEmpty)
    }

    func testAFieldsDateReadsAndWritesAsTheSchemaDoes() throws {
        let date = try XCTUnwrap(RichFieldDates.date("2026-11-08T09:30"))
        XCTAssertEqual(RichFieldDates.text(date, timed: true), "2026-11-08T09:30")
        XCTAssertEqual(RichFieldDates.text(date, timed: false), "2026-11-08")
        XCTAssertNil(RichFieldDates.date("Friday"))
    }

    // MARK: Card code (CardProgram.swift), as desktop's cardRuntime.ts checks it

    private var codeCard: [String: Any] {
        [
            "type": "composed", "title": "Tip Split ", "state": [["name": "people", "number": 2], ["name": "round", "on": false]],
            "code": "derive.each = 1",
            "sections": [["items": [
                ["kind": "metric", "label": "Each", "value": "0", "bind": [["to": "value", "expr": "each"]]],
                ["kind": "progress", "value": 0, "bind": [["to": "progress", "expr": "people"]]],
                ["kind": "field", "id": "people", "input": "stepper", "value": "2"],
                ["kind": "text", "text": "Unbound"],
            ]]],
            "actions": [["label": "Send", "action": "send", "target": "Split it", "bind": [["to": "target", "expr": "msg"]]]],
        ]
    }

    func testACardsCodeChangesOnlyWhatItsBindsMaySet() throws {
        let drawn: [String: Any] = [
            "sections": [["items": [
                ["kind": "metric", "value": "12.50\u{202E}", "label": "Hacked"],
                ["kind": "progress", "progress": 7],
                ["kind": "field", "value": "3", "label": "Hacked"],
                ["kind": "text", "text": "Changed"],
            ]]],
            "actions": [["label": "Send", "action": "send", "target": "/reset"]],
        ]
        let checked = CardCode.checkedCard(codeCard, drawn: drawn)
        let items = try XCTUnwrap((checked["sections"] as? [[String: Any]])?.first?["items"] as? [[String: Any]])
        XCTAssertEqual(items[0]["value"] as? String, "12.50")
        XCTAssertEqual(items[0]["label"] as? String, "Each", "a label no bind sets stays")
        XCTAssertEqual(items[1]["progress"] as? Double, 1)
        XCTAssertEqual(items[2]["value"] as? String, "3", "a field's value is the code's")
        XCTAssertNil(items[2]["label"])
        XCTAssertEqual(items[3]["text"] as? String, "Unbound")
        let actions = try XCTUnwrap(checked["actions"] as? [[String: Any]])
        XCTAssertEqual(actions[0]["target"] as? String, "Split it", "a send never says a command")
        XCTAssertNotNil(RichCard(normalized: checked, id: 0))
        XCTAssertEqual(CardCode.checkedCard(codeCard, drawn: nil)["title"] as? String, "Tip Split ")
    }

    func testATextFieldKeepsTheSpacesAndLineBreaksTyped() {
        let field: [String: Any] = ["kind": "field", "id": "note", "input": "text"]
        let typed = CardCode.checkedElement(field, drawn: ["value": "Buy milk \r\n\u{200B} and "])
        XCTAssertEqual(typed["value"] as? String, "Buy milk \n and ")
        let number: [String: Any] = ["kind": "field", "id": "n", "input": "number"]
        XCTAssertEqual(CardCode.checkedElement(number, drawn: ["value": " 3 "])["value"] as? String, "3")
    }

    func testACardsStateIsKeptInItsOwnShape() {
        let state: [String: Any] = ["people": 4, "round": true, "other": "x"]
        let entries = CardCode.stateEntries(codeCard, state: state)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0]["name"] as? String, "people")
        XCTAssertEqual(entries[0]["number"] as? Double, 4)
        XCTAssertEqual(entries[1]["on"] as? Bool, true)
        // A true is never a number, nor a number an on (as JSON reads them).
        let parsed = try? JSONSerialization.jsonObject(with: Data(#"{"people":true,"round":1}"#.utf8))
        XCTAssertTrue(CardCode.stateEntries(codeCard, state: parsed).isEmpty)
        let saved = CardCode.savedState(entries)
        XCTAssertEqual(saved["people"] as? Double, 4)
        XCTAssertEqual(saved["round"] as? Bool, true)
        XCTAssertEqual(CardCode.stateKey(codeCard), "tip split")
        XCTAssertEqual(CardCode.stateKey(["live": " Tips\u{0007}Now ", "title": "x"]), "tips now")
        XCTAssertEqual(CardCode.stateKey([:]), "card")
        XCTAssertTrue(CardCode.drawnBy(["card": [String: Any](), "state": [String: Any]()]))
        XCTAssertFalse(CardCode.drawnBy(["errors": ["nothing loaded"]]))
        XCTAssertEqual(RichCardStateAccess.readPath(profile: "default", sessionIDs: ["a", "b"]),
                       "/api/plugins/conduit_push/boards/card-state?profile=default&session=a&session=b")
    }

    func testASliderBelowZeroWithNoValueStartsAtWhatItShows() throws {
        let field = try XCTUnwrap(RichField(json: ["id": "t", "input": "slider", "max": -5]))
        XCTAssertEqual(field.startingValue, "0")
    }

    func testACardsCodeChangesOnlyTheHalfOfAChartItBinds() throws {
        let chart: [String: Any] = ["kind": "bar", "labels": ["A", "B"], "series": [["name": "Sales", "values": [1, 2]]]]
        let drawn: [String: Any] = ["chart": ["labels": ["C", "D"], "series": [["name": "Other", "values": [8, 9]]]]]
        func halves(_ keys: String...) throws -> ([String], [Double]) {
            let element: [String: Any] = ["kind": "chart", "chart": chart, "bind": keys.map { ["to": $0, "expr": "x"] }]
            let checked = try XCTUnwrap(CardCode.checkedElement(element, drawn: drawn)["chart"] as? [String: Any])
            let series = try XCTUnwrap(checked["series"] as? [[String: Any]])
            XCTAssertEqual(series.first?["name"] as? String, "Sales")
            let values = (series.first?["values"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
            return (checked["labels"] as? [String] ?? [], values)
        }
        let labels = try halves("labels")
        XCTAssertEqual(labels.0, ["C", "D"])
        XCTAssertEqual(labels.1, [1, 2])
        let values = try halves("values")
        XCTAssertEqual(values.0, ["A", "B"])
        XCTAssertEqual(values.1, [8, 9])
    }

    func testTheCardRuntimePageRunsOnlyItsOwnScript() throws {
        let runtime = try XCTUnwrap(CardRuntime.runtimeSource, "card-runtime.js ships in the app")
        XCTAssertTrue(runtime.contains("ConduitCardRuntime"))
        let script = CardRuntime.pageScript(runtime: runtime)
        XCTAssertFalse(script.contains("</script"))
        let policy = CardRuntime.pagePolicy(script: script)
        XCTAssertTrue(policy.hasPrefix("default-src 'none'; script-src 'sha256-"))
        XCTAssertTrue(policy.contains("'unsafe-eval'"))
        XCTAssertTrue(policy.contains("worker-src blob:"))
        XCTAssertTrue(CardRuntime.pageHTML(script: script).contains(policy))
        // The page checks an answer's size, before the app holds it.
        XCTAssertTrue(script.contains("const MAX=\(CardRuntime.maxAnswerBytes);"))
    }

    // MARK: Charts and tables among a card's elements

    private var chartCard: [String: Any] {
        ["type": "composed", "code": "x", "sections": [["items": [
            ["kind": "chart", "label": "Balance", "bind": [["to": "labels", "expr": "l"], ["to": "values", "expr": "v"]],
             "chart": ["kind": "area", "labels": ["a", "b"], "series": [["name": "S", "values": [1, 2]]], "unit": "km"]],
            ["kind": "table", "bind": [["to": "rows", "expr": "r"]], "table": ["columns": ["A", "B"], "rows": [["x", "1"]]]],
        ]]]]
    }

    private func drawn(_ chart: Any, _ table: Any) throws -> [RichElement] {
        let answer: [String: Any] = ["sections": [["items": [["chart": chart], ["table": table]]]]]
        let card = try XCTUnwrap(RichCard(normalized: CardCode.checkedCard(chartCard, drawn: answer), id: 0))
        return try XCTUnwrap(card.sections.first?.elements)
    }

    func testAChartAndATableInACardTakeWhatItsCodeWorkedOut() throws {
        let elements = try drawn(["kind": "pie", "labels": ["a", "b", "c"], "series": [["name": "no", "values": [1, 2.5, -3]]]],
                                 ["columns": ["no"], "rows": [["y", "2"], ["z", "3"]]])
        XCTAssertEqual(elements.map(\.kind), [.chart, .table])
        XCTAssertEqual(elements[0].label, "Balance")
        XCTAssertEqual(elements[0].chart?.kind, .area, "only what a bind sets changes")
        XCTAssertEqual(elements[0].chart?.labels, ["a", "b", "c"])
        XCTAssertEqual(elements[0].chart?.series, [RichChart.Series(name: "S", values: [1, 2.5, -3])])
        XCTAssertEqual(elements[1].table, RichTable(columns: ["A", "B"], rows: [["y", "2"], ["z", "3"]]))
        let none = try drawn([String: Any](), ["rows": [Any]()])
        XCTAssertEqual(none[1].table?.rows, [], "a filter can leave none")
    }

    func testAChartAndATableStayAsTheyCameWhenTheValuesDontFit() throws {
        let charts: [Any] = [
            NSNull(), ["labels": ["a"], "series": [["values": [1, 2]]]], ["labels": ["a", "b"], "series": [["values": [1, "x"]]]],
            ["labels": ["a", "b"], "series": [Any]()],
            ["labels": Array(repeating: "a", count: 61), "series": [["values": Array(repeating: 1, count: 61)]]],
        ]
        for chart in charts {
            XCTAssertEqual(try drawn(chart, NSNull())[0].chart?.series.first?.values, [1, 2])
        }
        let tables: [Any] = [["rows": [["x"]]], ["rows": "x"], ["rows": [["x", 1]]], ["rows": Array(repeating: ["x", "1"], count: 51)]]
        for table in tables {
            XCTAssertEqual(try drawn(NSNull(), table)[1].table?.rows, [["x", "1"]])
        }
    }

    func testAWaterfallGoesOnFromEachChange() throws {
        let chart = try XCTUnwrap(RichChart(json: ["kind": "waterfall", "labels": ["a", "b", "c"], "series": [["values": [5, -2, 4]], ["values": [1, 1, 1]]]]))
        XCTAssertEqual(chart.series.count, 1)
        XCTAssertEqual(chart.runningTotals.map(\.from), [0, 5, 3])
        XCTAssertEqual(chart.runningTotals.map(\.to), [5, 3, 7])
    }

    /// Every kind draws something as wide as it's given.
    @MainActor
    func testEveryKindOfChartDraws() throws {
        for kind in ["line", "bar", "area", "pie", "stacked", "donut", "scatter", "range", "waterfall", "histogram", "combo", "heatmap"] {
            let chart = try XCTUnwrap(RichChart(json: ["kind": kind, "labels": ["M", "T", "T"], "unit": "km",
                                                       "series": [["name": "A", "values": [3, 1, 2]], ["name": "A", "values": [4, 5, 6]]]]))
            let renderer = ImageRenderer(content: RichChartView(chart: chart).frame(width: 300))
            let size = try XCTUnwrap(renderer.uiImage?.size, kind)
            XCTAssertEqual(size.width, 300, accuracy: 1, kind)
            XCTAssertGreaterThan(size.height, 60, kind)
        }
    }

    /// WebKit compiles the page's no-network rules: a list it refuses (one
    /// with `|` in a filter) leaves the page unloaded and every card stopped.
    @MainActor
    func testTheCardRuntimeBlockListCompiles() {
        let compiled = expectation(description: "rule list compiled")
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "conduit-card-runtime-test", encodedContentRuleList: CardRuntime.blockEverything
        ) { list, error in
            XCTAssertNotNil(list, "\(String(describing: error))")
            compiled.fulfill()
        }
        wait(for: [compiled], timeout: 10)
        WKContentRuleListStore.default().removeContentRuleList(forIdentifier: "conduit-card-runtime-test") { _ in }
    }

    /// The page's script with a worker the test plays: what it posts on to
    /// the app.
    func testTheCardRuntimePagePassesOneAnswerPerAskAndFailsOneOverTheCap() throws {
        let context = try XCTUnwrap(JSContext())
        var thrown: [String] = []
        context.exceptionHandler = { _, error in thrown.append(error?.toString() ?? "") }
        context.evaluateScript("""
        var window = this, posted = [], workers = [];
        var webkit = {messageHandlers: {conduitCard: {postMessage: text => posted.push(JSON.parse(text))}}};
        var URL = {createObjectURL: () => "blob:x"};
        function Blob() {}
        function TextEncoder() {}
        TextEncoder.prototype.encode = text => ({length: unescape(encodeURIComponent(text)).length});
        function Worker() { this.asked = []; this.ended = false; workers.push(this) }
        Worker.prototype.postMessage = function (m) { this.asked.push(m.id) };
        Worker.prototype.terminate = function () { this.ended = true };
        var ask = id => conduitCard(JSON.stringify({card: "a", message: {op: "event", id}}));
        """)
        context.evaluateScript(CardRuntime.pageScript(runtime: "// runtime"))
        context.evaluateScript("""
        ask(1);
        [2, 1, 1, 1].forEach(id => workers[0].onmessage({data: {id}}));
        workers[0].onmessage({data: null});
        """)
        func number(_ script: String) -> Int32 { context.evaluateScript(script)?.toInt32() ?? -1 }
        XCTAssertEqual(number("posted.filter(m => m.answer).length"), 1, "unasked and repeated answers go no further")
        XCTAssertEqual(number("posted.filter(m => m.failed).length"), 0)
        // Under the cap in characters, over it in bytes.
        context.evaluateScript("ask(2); workers[0].onmessage({data: {id: 2, text: 'é'.repeat(\(CardRuntime.maxAnswerBytes / 2))}});")
        XCTAssertEqual(number("posted.filter(m => m.answer).length"), 1)
        XCTAssertEqual(number("posted.filter(m => m.failed && m.card === 'a').length"), 1)
        XCTAssertEqual(number("workers[0].ended ? 1 : 0"), 1)
        XCTAssertEqual(thrown, [])
    }

    // MARK: A card's code when its page comes late or goes (CardProgram)

    /// The runtime as a card's program sees it, played by the test: it starts
    /// when told, answers each ask with the state it was given (a change adds
    /// one person), and goes down when told.
    @MainActor
    private final class PlayedRuntime: CardRuntimeHosting {
        var starts = true
        var startsAfter: Duration = .zero
        var answers = true
        private(set) var loads: [[String: Any]] = []
        private(set) var forgotten: [String] = []
        /// The places of the changes and taps it heard.
        private(set) var heard: [String] = []
        /// The value of each, nil for a tap.
        private(set) var values: [String?] = []
        private var listeners: [String: (CardRuntime.Reply) -> Void] = [:]
        private var people: [String: Double] = [:]

        func prepare() async -> Bool {
            if startsAfter > .zero { try? await Task.sleep(for: startsAfter) }
            return starts
        }

        func listen(_ card: String, _ reply: @escaping (CardRuntime.Reply) -> Void) { listeners[card] = reply }

        func forget(_ card: String) {
            forgotten.append(card)
            listeners[card] = nil
        }

        func post(_ card: String, message: [String: Any]) async -> Bool {
            guard let listener = listeners[card] else { return false }
            if message["op"] as? String == "load" {
                loads.append(message)
                people[card] = (message["saved"] as? [String: Any])?["people"] as? Double ?? 2
            } else {
                people[card, default: 2] += 1
                heard.append((message["event"] as? [String: Any])?["path"] as? String ?? "")
                values.append((message["event"] as? [String: Any])?["value"] as? String)
            }
            guard answers else { return true }
            listener(.answer(["id": message["id"] ?? 0, "card": message["card"] ?? [String: Any](),
                              "state": ["people": people[card] ?? 2, "round": false]]))
            return true
        }

        func loseThePage() {
            let all = listeners
            listeners = [:]
            all.values.forEach { $0(.pageLost) }
        }

        func savedPeople(_ load: Int) -> Double? {
            loads.indices.contains(load) ? (loads[load]["saved"] as? [String: Any])?["people"] as? Double : nil
        }
    }

    /// A host that keeps one card's state, as another device may change it.
    @MainActor
    private final class KeepingHost {
        var people: Double? = 3
        var reads = 0
        var answersReads = true
        var saves: [Double] = []
        var takesSaves = true

        var access: RichCardStateAccess {
            RichCardStateAccess(read: { [weak self] in
                guard let self else { return nil }
                self.reads += 1
                guard self.answersReads else { return nil }
                guard let people = self.people else { return [:] }
                return ["tip split": [["name": "people", "number": people]]]
            }, save: { [weak self] body in
                guard let self, self.takesSaves else { return false }
                let entries = body["state"] as? [[String: Any]] ?? []
                let people = entries.first { $0["name"] as? String == "people" }?["number"] as? Double
                self.saves.append(people ?? -1)
                self.people = people
                return true
            })
        }
    }

    @MainActor
    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what, file: file, line: line)
    }

    @MainActor
    func testAPageSlowToStartDoesntStopTheCardThatMadeIt() async throws {
        let runtime = PlayedRuntime()
        runtime.startsAfter = CardCode.loadLimit + .milliseconds(300)
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil)
        await waitUntil("the card draws once the page is up") { program.running }
        XCTAssertFalse(program.stopped)
    }

    @MainActor
    func testAnIdleCardStartsAgainEachTimeAnotherTakesThePageDown() async throws {
        let runtime = PlayedRuntime()
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil)
        await waitUntil("it starts") { program.answers == 1 }
        for loss in 1...CardCode.restartsInAll {
            runtime.loseThePage()
            await waitUntil("it starts again after loss \(loss)") { program.answers == loss + 1 }
            XCTAssertTrue(program.running)
        }
        // Not for ever: code can take the page down from a timer of its own.
        runtime.loseThePage()
        await waitUntil("then it stops") { program.stopped }
        XCTAssertEqual(runtime.loads.count, CardCode.restartsInAll + 1)
    }

    @MainActor
    func testACardWorkingEachTimeThePageGoesStopsSooner() async throws {
        let runtime = PlayedRuntime()
        runtime.answers = false
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil)
        for loss in 0...CardCode.restartsWhileBusy {
            await waitUntil("load \(loss + 1) is asked") { runtime.loads.count == loss + 1 }
            XCTAssertFalse(program.stopped)
            runtime.loseThePage()
        }
        await waitUntil("it stops") { program.stopped }
        XCTAssertEqual(runtime.loads.count, CardCode.restartsWhileBusy + 1)
    }

    @MainActor
    func testARestartedCardTakesWhatAnotherDeviceSavedSince() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access)
        await waitUntil("it starts") { program.answers == 1 }
        XCTAssertEqual(runtime.savedPeople(0), 3)
        host.people = 7
        runtime.loseThePage()
        await waitUntil("it starts again") { program.answers == 2 }
        XCTAssertEqual(host.reads, 2)
        XCTAssertEqual(runtime.savedPeople(1), 7, "the newer state on the host, not its own older one")
        program.end()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.saves, [], "nothing was changed here, so nothing is saved")
        XCTAssertEqual(host.people, 7)
    }

    /// A restart whose host can't be read saves nothing over what another
    /// device may have saved, and saves again once a start reads it.
    @MainActor
    func testARestartedCardWhoseHostCantBeReadSavesNothingUntilItIs() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access)
        await waitUntil("it starts") { program.answers == 1 }
        host.people = 7
        host.answersReads = false
        runtime.loseThePage()
        await waitUntil("it starts again") { program.answers == 2 }
        XCTAssertEqual(runtime.savedPeople(1), 3, "on its own state")
        program.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { program.answers == 3 }
        try? await Task.sleep(for: CardCode.saveAfter + .milliseconds(200))
        XCTAssertEqual(host.saves, [])
        XCTAssertEqual(host.people, 7)
        host.answersReads = true
        runtime.loseThePage()
        await waitUntil("it starts once more") { program.answers == 4 }
        XCTAssertEqual(runtime.savedPeople(2), 7, "the host's newer state")
        program.change(path: "sections.0.items.2", fieldID: "people", value: "8")
        await waitUntil("the change is answered") { program.answers == 5 }
        program.end()
        await waitUntil("and it saves again") { host.saves == [8] }
    }

    /// A page that goes down before it's up never ran the card's code, so
    /// it isn't held against it.
    @MainActor
    func testACardStillWaitingForThePageIsntTakenForTheCause() async throws {
        let runtime = PlayedRuntime()
        runtime.startsAfter = .milliseconds(300)
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil)
        for _ in 0...CardCode.restartsWhileBusy {
            try? await Task.sleep(for: .milliseconds(50))
            runtime.loseThePage()
        }
        await waitUntil("it starts") { program.running }
        XCTAssertFalse(program.stopped)
    }

    @MainActor
    func testARestartedCardKeepsAChangeTheHostDoesntHaveYet() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access)
        await waitUntil("it starts") { program.answers == 1 }
        program.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { program.answers == 2 }
        runtime.loseThePage()
        await waitUntil("it starts again") { program.answers == 3 }
        XCTAssertEqual(host.reads, 1, "its own change is newer: the host isn't asked")
        XCTAssertEqual(runtime.savedPeople(1), 4)
        program.end()
        await waitUntil("the change is saved") { host.saves == [4] }
    }

    @MainActor
    func testACardLetGoWithoutEndingStopsItsWorkerAndSaves() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        var program: CardProgram? = CardProgram(runtime: runtime)
        program?.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access)
        await waitUntil("it starts") { program?.answers == 1 }
        program?.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { program?.answers == 2 }
        XCTAssertEqual(runtime.forgotten, [])
        weak var gone = program
        program = nil
        await waitUntil("the program goes") { gone == nil }
        await waitUntil("its worker stops") { runtime.forgotten.count == 1 }
        await waitUntil("its last change is saved") { host.saves == [4] }
    }

    // MARK: A card a reply is still writing (ReplyCards, GrowingCards)

    @MainActor
    func testACardThatGrowsGoesOnFromWhatItsUserDidToIt() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        let first = GrowingCard(markup: "<Card title=\"Grows in place\">", chat: "c", owner: program)
        GrowingCards.add(first)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access, growing: first)
        await waitUntil("it starts") { program.answers == 1 }
        program.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { program.answers == 2 }
        XCTAssertTrue(first.unanswered.isEmpty)

        var grown = codeCard
        grown["sections"] = (codeCard["sections"] as? [[String: Any]] ?? []) + [["items": [["kind": "text", "text": "More"]]]]
        let before = GrowingCards.before("<Card title=\"Grows in place\"><Text>More</Text>", chat: "c", sameChat: { $0 == $1 })
        XCTAssertTrue(before === first)
        let second = GrowingCard(markup: "<Card title=\"Grows in place\"><Text>More</Text>", chat: "c", owner: program)
        GrowingCards.add(second)
        program.start(try XCTUnwrap(RichCard(normalized: grown, id: 0)), access: host.access, growing: second, from: before)
        XCTAssertTrue(program.running, "it shows what it was until the new one is drawn")
        await waitUntil("the grown card draws") { program.answers == 3 }
        XCTAssertEqual(runtime.savedPeople(1), 4, "on the value the user left, not the host's")
        XCTAssertEqual(host.reads, 1, "it declares nothing new, so the host isn't asked again")
        XCTAssertEqual(program.drawn?.sections.count, 2)
        program.end()
        await waitUntil("the change is saved") { host.saves == [4] }
    }

    @MainActor
    func testANumberHalfTypedStaysAsTheCardGrows() async throws {
        let runtime = PlayedRuntime()
        let program = CardProgram(runtime: runtime)
        let first = GrowingCard(markup: "<Card title=\"Half typed\">", chat: "c", owner: program)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil, growing: first)
        await waitUntil("it starts") { program.answers == 1 }
        program.hold(fieldID: "people")
        let second = GrowingCard(markup: "<Card title=\"Half typed\"><Text>a</Text>", chat: "c", owner: program)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil, growing: second, from: first)
        await waitUntil("the grown card draws") { program.answers == 2 }
        XCTAssertTrue(program.isPending("people"), "what's typed stays until it's a number")
        program.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { program.answers == 3 }
        XCTAssertFalse(program.isPending("people"))
        XCTAssertTrue(second.held.isEmpty)
        program.end()
    }

    @MainActor
    func testABlockWhoseHostDoesntAnswerShowsItsCodeWhileItsWritten() async {
        let model = ReplyCardModel(kept: ReplyCards())
        let access = ReplyCardAccess { _, _ in nil }
        var markup = "<Card>"
        for _ in 0..<ReplyCardModel.missesAllowed {
            XCTAssertFalse(model.unreachable)
            model.write(markup, isFinal: false, access: access)
            try? await Task.sleep(for: .milliseconds(40))
            markup += "<Divider />"
        }
        XCTAssertTrue(model.unreachable)
    }

    @MainActor
    func testASettledRowTakesUpTheCardOfTheRowItReplaces() throws {
        let program = CardProgram(runtime: PlayedRuntime())
        let streamed = GrowingCard(markup: "<Card title=\"Settles\"><Text>a</Text>", chat: "c", owner: program)
        GrowingCards.add(streamed)
        let whole = streamed.markup + "</Card>"
        let same: @MainActor (String, String) -> Bool = { $0 == $1 }
        XCTAssertTrue(GrowingCards.before(whole, chat: "c", sameChat: same) === streamed)
        XCTAssertNil(GrowingCards.before(whole, chat: "d", sameChat: same), "another chat's")
        XCTAssertTrue(GrowingCards.before(whole, chat: "d", sameChat: { _, _ in true }) === streamed, "the chat under another id")
        XCTAssertNil(GrowingCards.before("<Card title=\"Other\">", chat: "c", sameChat: same), "a card it didn't grow into")
        streamed.leftAt = Date()
        XCTAssertTrue(GrowingCards.before(whole, chat: "c", sameChat: same) === streamed)
        streamed.leftAt = Date(timeIntervalSinceNow: -GrowingCards.keptFor - 1)
        XCTAssertNil(GrowingCards.before(whole, chat: "c", sameChat: same), "one long gone")
    }

    @MainActor
    func testAWrittenCardIsOnlyTakenUpByItsOwnBlock() {
        let program = CardProgram(runtime: PlayedRuntime())
        let first = GrowingCard(markup: "<Card title=\"Twice\"><Text>a</Text>", chat: "c", owner: program)
        first.whole = first.markup + "</Card>"
        GrowingCards.add(first)
        let same: @MainActor (String, String) -> Bool = { $0 == $1 }
        let longer = first.markup + "<Text>b</Text>"
        XCTAssertNil(GrowingCards.before(longer, chat: "c", sameChat: same), "a later card that starts the same")
        XCTAssertNil(GrowingCards.before(longer, whole: longer + "</Card>", chat: "c", sameChat: same))
        XCTAssertTrue(GrowingCards.before(first.markup, whole: first.whole, chat: "c", sameChat: same) === first, "its settled row")
    }

    @MainActor
    func testWhatsDoneBeforeTheCodeAnswersReachesTheCodeItGrowsInto() async throws {
        let runtime = PlayedRuntime()
        let program = CardProgram(runtime: runtime)
        let first = GrowingCard(markup: "<Card title=\"Early\">", chat: "c", owner: program)
        first.unanswered["people"] = ("sections.0.items.2", "4", 2)
        first.runs = [(1, "actions.0")]
        let second = GrowingCard(markup: "<Card title=\"Early\"><Text>a</Text>", chat: "c", owner: program)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil, growing: second, from: first)
        XCTAssertTrue(program.isPending("people"))
        XCTAssertEqual(second.runs.map(\.path), ["actions.0"])
        await waitUntil("the load, the change and the tap are answered") { program.answers == 3 }
        XCTAssertFalse(program.isPending("people"))
        XCTAssertTrue(second.unanswered.isEmpty)
        XCTAssertTrue(second.runs.isEmpty)
        XCTAssertEqual(runtime.heard, ["actions.0", "sections.0.items.2"], "in the order they were made")
        program.end()
    }

    @MainActor
    func testATapItsRowNeverSawAnsweredGoesWithTheCard() async throws {
        let runtime = PlayedRuntime()
        let program = CardProgram(runtime: runtime)
        let row = GrowingCard(markup: "<Card title=\"Gone\">", chat: "c", owner: program)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: nil, growing: row)
        await waitUntil("it starts") { program.answers == 1 }
        runtime.answers = false
        program.run(path: "actions.0")
        try? await Task.sleep(for: .milliseconds(30))
        program.end()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(row.runs.map(\.path), ["actions.0"], "the settled row's code hears it")
    }

    @MainActor
    func testASettledRowSavesWhatTheStreamedOneCouldnt() async throws {
        let host = KeepingHost()
        host.takesSaves = false
        let streamed = CardProgram(runtime: PlayedRuntime())
        let settled = CardProgram(runtime: PlayedRuntime())
        let card = try XCTUnwrap(RichCard(normalized: codeCard, id: 0))
        let first = GrowingCard(markup: "<Card title=\"Unsaved\">", chat: "c", owner: streamed)
        streamed.start(card, access: host.access, growing: first)
        await waitUntil("it starts") { streamed.answers == 1 }
        streamed.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        await waitUntil("the change is answered") { streamed.answers == 2 }
        let second = GrowingCard(markup: "<Card title=\"Unsaved\"></Card>", chat: "c", owner: settled)
        settled.start(card, access: host.access, growing: second, from: first)
        XCTAssertNil(first.saver, "one card at a time saves it")
        streamed.end()
        await waitUntil("the settled row draws") { settled.answers == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.saves, [], "the host took nothing")
        host.takesSaves = true
        settled.end()
        await waitUntil("the settled row's end saves it") { host.saves == [4] }
    }

    @MainActor
    func testWhatACardWaitsForGoesToOneCardOnly() async throws {
        let runtime = PlayedRuntime()
        let streamed = CardProgram(runtime: runtime)
        let settled = CardProgram(runtime: runtime)
        let card = try XCTUnwrap(RichCard(normalized: codeCard, id: 0))
        let first = GrowingCard(markup: "<Card title=\"Once\">", chat: "c", owner: streamed)
        streamed.start(card, access: nil, growing: first)
        await waitUntil("it starts") { streamed.answers == 1 }
        runtime.answers = false
        streamed.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        streamed.run(path: "sections.0.items.3")
        XCTAssertFalse(first.unanswered.isEmpty)
        XCTAssertFalse(first.runs.isEmpty)
        let second = GrowingCard(markup: "<Card title=\"Once\"></Card>", chat: "c", owner: settled)
        settled.start(card, access: nil, growing: second, from: first)
        XCTAssertFalse(second.unanswered.isEmpty)
        XCTAssertFalse(second.runs.isEmpty)
        XCTAssertTrue(first.unanswered.isEmpty)
        XCTAssertTrue(first.runs.isEmpty)
        // Another block that starts the same goes on from neither.
        second.whole = second.markup
        GrowingCards.add(first)
        GrowingCards.add(second)
        XCTAssertNil(GrowingCards.before("<Card title=\"Once\"><Divider />", chat: "c", sameChat: { $0 == $1 }))
        streamed.end()
        settled.end()
    }

    @MainActor
    func testAChangeWaitingWhenTheHostStartsToKeepStateStillGoes() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        let card = try XCTUnwrap(RichCard(normalized: codeCard, id: 0))
        let row = GrowingCard(markup: "<Card title=\"Capable\">", chat: "c", owner: program)
        program.start(card, access: nil, growing: row)
        await waitUntil("it starts") { program.answers == 1 }
        runtime.answers = false
        program.change(path: "sections.0.items.2", fieldID: "people", value: "4")
        try? await Task.sleep(for: .milliseconds(30))
        runtime.answers = true
        program.start(card, access: host.access, growing: row)
        XCTAssertTrue(program.isPending("people"))
        await waitUntil("the load and the change are answered") { program.answers == 3 }
        XCTAssertEqual(host.reads, 1, "the host's state is read first")
        XCTAssertEqual(runtime.savedPeople(1), 3)
        XCTAssertEqual(runtime.values, ["4", "4"], "asked, then asked again")
        XCTAssertTrue(row.unanswered.isEmpty)
        program.end()
    }

    @MainActor
    func testABlockWhoseEndIsntAnsweredSaysSoAndRecovers() async {
        var answers = true
        let access = ReplyCardAccess { markup, _ in
            answers ? .card(ReplyCard(markup: markup, card: nil, markdown: markup)) : nil
        }
        let model = ReplyCardModel(kept: ReplyCards())
        model.write("<Card><Text>a</Text>", isFinal: false, access: access)
        await waitUntil("the part shows") { model.shown != nil }
        answers = false
        for part in 1...ReplyCardModel.missesAllowed {
            model.write("<Card><Text>a</Text>" + String(repeating: "<Divider />", count: part), isFinal: false, access: access)
            try? await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertTrue(model.unreachable)
        answers = true
        model.write("<Card><Text>a</Text></Card>", isFinal: true, access: access)
        await waitUntil("the whole card shows") { model.shown?.markdown == "<Card><Text>a</Text></Card>" }
        XCTAssertFalse(model.unreachable)
    }

    @MainActor
    func testAnAskSentBeforeTheKeptCardShowsDoesntReplaceIt() async {
        let kept = ReplyCards()
        let whole = "<Card><Text>a</Text></Card>"
        kept.keep(ReplyCard(markup: whole, card: nil, markdown: "whole"), markup: whole, isFinal: true)
        var answered = false
        let access = ReplyCardAccess { markup, _ in
            try? await Task.sleep(for: .milliseconds(60))
            answered = true
            return .card(ReplyCard(markup: markup, card: nil, markdown: "part"))
        }
        let model = ReplyCardModel(kept: kept)
        model.write("<Card><Text>a</Text>", isFinal: false, access: access)
        try? await Task.sleep(for: .milliseconds(20))
        model.write(whole, isFinal: true, access: access)
        XCTAssertEqual(model.shown?.markdown, "whole")
        await waitUntil("the part's answer comes") { answered }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.shown?.markdown, "whole")
    }

    func testAGrownCardKeepsWhatWasTypedInAFieldNoStateHolds() throws {
        let card: [String: Any] = ["type": "composed", "sections": [["items": [
            ["kind": "field", "id": "name", "input": "text"],
            ["kind": "field", "id": "people", "input": "stepper", "value": "2", "bind": [["to": "value", "expr": "people"]]],
        ]]]]
        let before: [String: Any] = ["sections": [["items": [
            ["kind": "field", "id": "name", "value": "Mei"], ["kind": "field", "id": "people", "value": "5"],
        ]]]]
        let sections = try XCTUnwrap(CardCode.withFields(card, from: before)["sections"] as? [[String: Any]])
        let items = try XCTUnwrap(sections.first?["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["value"] as? String }, ["Mei", "2"], "a bound field shows its state's value")
    }

    func testTheCardsAReplyWritesAreCutFromItsWords() {
        let block = "```ui\n<Card title=\"Bagels\">\n</Card>\n```"
        let text = "Here:\n\(block)\nDone."
        XCTAssertEqual(TranscriptDirectives.cardPieces(in: text), [
            .text("Here:"), .card("<Card title=\"Bagels\">\n</Card>"), .text("Done."),
        ])
        XCTAssertEqual(TranscriptDirectives.cardPieces(in: "~~~UI\n<Card>"), [.card("<Card>")],
                       "one still being written")
        let example = "````\n\(block)\n````"
        XCTAssertEqual(TranscriptDirectives.cardPieces(in: example), [.text(example)], "an example in another block")
        XCTAssertFalse(TranscriptDirectives.writesCard("```uix\n<Card>\n```"))
        XCTAssertEqual(TranscriptDirectives.cardTitle("<Card live='b' title='Tip split'>"), "Tip split")
        XCTAssertNil(TranscriptDirectives.cardTitle("<Card>"))
        XCTAssertEqual(PreviewText.plain(text), "Here: 🗂 Bagels Done.")
        XCTAssertEqual(TranscriptDirectives.naming(in: text), "Here:\n(a card in the chat: Bagels)\nDone.")
    }

    func testACardAReplyWritesIsSaidByItsTitleAsItStreams() {
        func said(_ reply: String, every size: Int) -> String {
            var filter = SpokenMediaTagFilter()
            var said = ""
            var rest = Substring(reply)
            while !rest.isEmpty {
                said += filter.feed(String(rest.prefix(size)))
                rest = rest.dropFirst(size)
            }
            return said + filter.finish()
        }
        for fence in ["```", "~~~~"] {
            let card = "\(fence)ui\n<Card title=\"Bagels\">\n<Text>`Plain` MEDIA:/a.png</Text>\n</Card>\n\(fence)"
            for size in [1, 2, 3, 7, 200] {
                XCTAssertEqual(said("Here:\n\(card)\nDone.", every: size), "Here:\nBagels.\nDone.", "split every \(size)")
                XCTAssertEqual(said(card, every: size), "Bagels.", "a card alone, split every \(size)")
            }
        }
        XCTAssertEqual(said("```ui\n<Card title=\"Cut off\">\n<Te", every: 4), "Cut off.", "one never closed")
        let code = "```swift\nlet a = 1\n```\n`b` and ~5 more"
        XCTAssertEqual(said(code, every: 1), code, "other code as it was")
    }

    func testOnlyWhatDrawsIsAskedForWhileACardIsWritten() {
        XCTAssertEqual(ReplyCards.askable("<Card title=\"a", isFinal: false), "")
        XCTAssertEqual(ReplyCards.askable("<Card><Text>Hel", isFinal: false), "<Card><Text>")
        XCTAssertEqual(ReplyCards.askable("<Card><Text>Hel", isFinal: true), "<Card><Text>Hel")
    }

    func testThePluginsAnswerForABlock() throws {
        let card: [String: Any] = ["type": "composed", "title": "T", "sections": [["items": [["kind": "text", "text": "a"]]]]]
        guard case .card(let read)? = ReplyCardAccess.read(["cards": [["card": card, "markdown": "a"]]], markup: "<Card>") else {
            return XCTFail("not read")
        }
        XCTAssertEqual(read.card?.title, "T")
        XCTAssertEqual(read.markdown, "a")
        guard case .nothing? = ReplyCardAccess.read(["cards": [NSNull()]], markup: "<Card>") else { return XCTFail("nothing draws") }
        XCTAssertNil(ReplyCardAccess.read(nil, markup: "<Card>"), "no answer")
        XCTAssertNil(ReplyCardAccess.read(["cards": [Any]()], markup: "<Card>"))
        let entry: [String: Any] = ["card": card, "markdown": "a", "filled": ["temp"]]
        guard case .card(let filled)? = ReplyCardAccess.read(["cards": [entry]], markup: "<Card>") else { return XCTFail("not read") }
        XCTAssertEqual(filled.filled, ["temp"])
        XCTAssertEqual(read.filled, [])
    }

    /// As the plugin writes them (its test_card_data.py checks the same
    /// expression takes them out).
    func testABlockWithItsAnswersInIsTheSameCard() {
        let bare = "<Card>\n<Data name=\"t\" args={{city: \"Boston\"}} start={72} /><DATA name=\"u\" start=\"-\" />\n</Card>"
        let filled = "<Card>\n<Data got={41} name=\"t\" args={{city: \"Boston\"}} start={72} />"
            + "<DATA got={{error: \"it said \\u007bno\\u007d\"}} name=\"u\" start=\"-\" />\n</Card>"
        XCTAssertEqual(ReplyCards.unfilled(filled), bare)
        XCTAssertEqual(ReplyCards.unfilled(bare), bare)
        XCTAssertEqual(ReplyCards.unfilled("<Data got={[\"a, b\", \"\\u003cc\"]} name=\"t\" />"), "<Data name=\"t\" />")
    }

    @MainActor
    func testASettledCardWithItsAnswersInStartsFromTheOneThatStreamed() async {
        let bare = "<Card><Data name=\"t\" start={72} /></Card>"
        let filled = "<Card><Data got={41} name=\"t\" start={72} /></Card>"
        let kept = ReplyCards()
        kept.keep(ReplyCard(markup: bare, card: nil, markdown: "72", filled: ["t"]), markup: bare, isFinal: true)
        let model = ReplyCardModel(kept: kept)
        let access = ReplyCardAccess { markup, _ in .card(ReplyCard(markup: markup, card: nil, markdown: "41", filled: ["t"])) }
        model.write(filled, isFinal: true, access: access)
        XCTAssertEqual(model.shown?.markdown, "72", "no gap while it's asked for")
        await waitUntil("its answer shows") { model.shown?.markdown == "41" }
        XCTAssertNil(kept.earlier(bare), "a whole block starts from none but its own")
    }

    /// The host kept a number of people for this card (KeepingHost), and a
    /// tool's answer is what gives it now.
    @MainActor
    func testASavedOrHeldValueNeverSetsBackOneAToolsAnswerGives() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        let card = try XCTUnwrap(RichCard(normalized: codeCard, id: 0))
        let cards = (0..<4).map { _ in GrowingCard(markup: "<Card title=\"Filled\"></Card>", chat: "c", owner: program) }
        program.start(card, access: host.access, growing: cards[0])
        await waitUntil("it starts") { program.answers == 1 }
        XCTAssertEqual(runtime.savedPeople(0), 3, "no tool gave it yet")
        program.start(card, access: host.access, growing: cards[1], from: cards[0], filled: ["people"])
        await waitUntil("the filled card draws") { program.answers == 2 }
        XCTAssertNil(runtime.savedPeople(1), "not what the card held")
        program.change(path: "sections.0.items.0", fieldID: "people", value: "3")
        await waitUntil("the user moves it") { program.answers == 3 }
        program.start(card, access: host.access, growing: cards[2], from: cards[1], filled: ["people"])
        await waitUntil("it goes on") { program.answers == 4 }
        XCTAssertEqual(runtime.savedPeople(2), 3, "the user set it after the answer came")
        var answered = codeCard
        answered["state"] = [["name": "people", "number": 5], ["name": "round", "on": false]] as [[String: Any]]
        program.start(try XCTUnwrap(RichCard(normalized: answered, id: 0)), access: host.access, growing: cards[3],
                      from: cards[2], filled: ["people"])
        await waitUntil("the new answer draws") { program.answers == 5 }
        XCTAssertNil(runtime.savedPeople(3), "the tool gave another value since")
        program.end()

        let fresh = CardProgram(runtime: runtime)
        host.people = 8
        fresh.start(card, access: host.access, filled: ["people"])
        await waitUntil("it starts") { fresh.answers == 1 }
        XCTAssertNil(runtime.savedPeople(4), "not what the host kept")
        fresh.end()
    }

    /// The page going down keeps what the user set, over the host's older
    /// value, and its save still goes.
    @MainActor
    func testAFilledValueTheUserSetOutlivesThePage() async throws {
        let runtime = PlayedRuntime()
        let host = KeepingHost()
        let program = CardProgram(runtime: runtime)
        program.start(try XCTUnwrap(RichCard(normalized: codeCard, id: 0)), access: host.access, filled: ["people"])
        await waitUntil("it starts") { program.answers == 1 }
        runtime.loseThePage()
        await waitUntil("it starts again") { program.answers == 2 }
        XCTAssertEqual(runtime.savedPeople(1), 2, "the tool's, not the host's 3")
        program.change(path: "sections.0.items.0", fieldID: "people", value: "3")
        await waitUntil("the user moves it") { program.answers == 3 }
        runtime.loseThePage()
        await waitUntil("it starts again") { program.answers == 4 }
        XCTAssertEqual(runtime.savedPeople(2), 3, "what the user set")
        await waitUntil("and it's saved") { host.saves == [3] }
        program.end()
    }

    /// An answer equal to the value the card started with draws the same
    /// card, but its value is the tool's from then on.
    @MainActor
    func testACardWhoseValueAToolGaveIsntTheOneBeforeIt() {
        let card = ReplyCard(markup: "<Card>", card: nil, markdown: "72")
        var given = card
        given.filled = ["t"]
        XCTAssertFalse(given.looksLike(card))
        XCTAssertTrue(given.looksLike(given))
    }

    func testAnExportedCardIsTheOneOnScreen() {
        let loan: [String: Any] = ["type": "composed", "title": "Loan", "code": "x", "actions": [["label": "Go", "action": "run"]], "sections": [
            ["items": [["kind": "field", "id": "rate", "value": "3"], ["kind": "chart", "label": "Balance"], ["kind": "button", "label": "Run"]]],
            ["items": [["kind": "table"]]],
        ]]
        XCTAssertEqual(CardExport.data(in: loan), ["Balance", nil])
        XCTAssertEqual(CardExport.data(in: ["type": "table", "title": "Prices", "table": [String: Any]()]), ["Prices"])
        let set = CardExport.card(loan, values: ["rate": "4.5"])
        let items = ((set["sections"] as? [[String: Any]])?.first?["items"] as? [[String: Any]]) ?? []
        XCTAssertEqual(items.first?["value"] as? String, "4.5")
        let still = CardExport.still(set)
        XCTAssertNil(still["code"])
        XCTAssertNil(still["actions"])
        XCTAssertEqual(((still["sections"] as? [[String: Any]])?.first?["items"] as? [[String: Any]])?.count, 3, "each part keeps its place")
        XCTAssertEqual(CardExport.filename("Loan: a/b\n\"c\"", "png"), "Loan a b c.png")
        XCTAssertEqual(CardExport.filename(" ", "csv"), "Card.csv")
        XCTAssertEqual(CardExport(["markdown": "m", "tables": [["title": NSNull(), "csv": "a"]]])?.tables, [.init(title: nil, csv: "a")])
        XCTAssertNil(CardExport(["error": "no"]))
    }

    /// The whole card, with a table wider than a phone and more rows than
    /// the card shows at first.
    @MainActor
    func testACardsPictureHoldsAllOfIt() async throws {
        let columns = (1...12).map { "Column \($0)" }
        let rows = (1...30).map { row in columns.map { _ in String(row * 1_234_567) } }
        let card: [String: Any] = ["type": "composed", "title": "Years", "sections": [["items": [
            ["kind": "text", "text": "Every year"], ["kind": "table", "table": ["columns": columns, "rows": rows]],
        ]]]]
        let data = await CardPicture.png(of: card, in: EnvironmentValues())
        let picture = try XCTUnwrap(try XCTUnwrap(data).withUnsafeBytes { UIImage(data: Data($0)) }?.cgImage)
        XCTAssertGreaterThan(picture.width, 1_200, "every column")
        XCTAssertGreaterThan(picture.height, 1_500, "every row")
        // The last rows are drawn: the foot isn't one flat color.
        let foot = try XCTUnwrap(picture.cropping(to: CGRect(x: 0, y: picture.height - 220, width: picture.width, height: 120)))
        let shades = try XCTUnwrap(foot.dataProvider?.data as Data?)
        XCTAssertGreaterThan(Set(shades).count, 8)
    }

    /// A page kept on another dashboard goes by that dashboard's plugin, not the one on screen's.
    @MainActor
    func testAKeptPageExportsWhenItsOwnDashboardCan() {
        let here = SavedDashboard(id: UUID(), label: "Here", normalizedURL: "https://here-\(UUID().uuidString.lowercased()).invalid")
        let far = SavedDashboard(id: UUID(), label: "Far", normalizedURL: "https://far-\(UUID().uuidString.lowercased()).invalid")
        let appState = AppState(dashboardRegistry: SavedDashboardRegistry(activeDashboardID: here.id, dashboards: [here, far]))
        let connection = HermesConnection(baseUrl: far.normalizedURL, ticket: "t")
        let client = HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false)
        let held = HeldDashboardRequests(baseURL: far.normalizedURL, dashboardID: far.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[far.id] = kept
        let page = PageSource(profile: "default", dashboardID: far.id)
        XCTAssertFalse(appState.pagesClient(for: page).exports, "not told yet")
        kept.runtime.notifierPlugin.state = .reported(version: nil, capabilities: [CardExportAccess.capability])
        XCTAssertTrue(appState.pagesClient(for: page).exports)
        XCTAssertFalse(appState.pagesClient(for: PageSource(profile: "default")).exports)
    }

    /// Its live picture, or the frame it's scrubbed to.
    @MainActor
    func testACardsPictureShowsTheFrameItIsScrubbedTo() async throws {
        let appState = AppState()
        let files = GatewayMediaDataURLResolver(appState: appState, profile: "default")
        // The first frame is wide and low, the live one square: each makes its own height.
        for (path, mtime, size) in [("/opt/data/a.png", 1, CGSize(width: 400, height: 40)), ("/opt/data/b.png", 2, CGSize(width: 400, height: 400))] {
            let image = UIGraphicsImageRenderer(size: size).image { drawn in
                UIColor.systemBlue.setFill()
                drawn.fill(CGRect(origin: .zero, size: size))
            }
            let key = try XCTUnwrap(files.imageCacheKey(forCardMediaPath: path, mtime: Int64(mtime)))
            TranscriptPictureMemory.remember(image, for: key, savingTo: nil)
        }
        defer { TranscriptPictureMemory.forgetAll() }
        var environment = EnvironmentValues()
        environment.gatewayMediaFiles = files
        let card: [String: Any] = ["type": "composed", "title": "Screen", "live": "screen",
                                   "frames": [["url": "MEDIA:/opt/data/a.png", "mtime": 1], ["url": "MEDIA:/opt/data/b.png", "mtime": 2]],
                                   "sections": [["items": [["kind": "image", "url": "MEDIA:/opt/data/b.png", "mtime": 2]]]]]
        func height(_ look: CardLook) async throws -> Int {
            let data = await CardPicture.png(of: card, as: look, in: environment)
            return try XCTUnwrap(try XCTUnwrap(data).withUnsafeBytes { UIImage(data: Data($0)) }?.cgImage).height
        }
        let live = try await height(CardLook())
        let scrubbed = try await height(CardLook(frame: .gateway(path: "/opt/data/a.png", mtime: 1)))
        XCTAssertGreaterThan(live, scrubbed + 100)
    }

    /// An image low in a grid that has left the memory cache is loaded again before the picture's taken.
    @MainActor
    func testACardsPictureHoldsAnImageThatLoadsAgain() async throws {
        let appState = AppState()
        let files = GatewayMediaDataURLResolver(appState: appState, profile: "default")
        let path = "/opt/data/\(UUID().uuidString).png"
        let key = try XCTUnwrap(files.imageCacheKey(forCardMediaPath: path, mtime: 1))
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400)).pngData { drawn in
            UIColor.systemBlue.setFill()
            drawn.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        }
        let kept = try XCTUnwrap(TranscriptImageCache.store(bytes, fileExtension: "png", for: key))
        defer {
            try? FileManager.default.removeItem(at: kept)
            TranscriptPictureMemory.forgetAll()
        }
        XCTAssertNil(TranscriptPictureMemory.image(for: key))
        var environment = EnvironmentValues()
        environment.gatewayMediaFiles = files
        let lines: [[String: Any]] = (1...12).map { ["kind": "text", "text": "Line \($0)"] }
        let card: [String: Any] = ["type": "composed", "title": "Grid", "sections": [
            ["items": lines],
            ["layout": "grid", "items": [["kind": "image", "url": "MEDIA:\(path)", "mtime": 1]]],
        ]]
        let loaded = await CardPicture.png(of: card, in: environment)
        XCTAssertNotNil(TranscriptPictureMemory.image(for: key), "it was loaded")
        let fromMemory = await CardPicture.png(of: card, in: environment)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded, fromMemory)
    }

    @MainActor
    func testACardsPictureWaitsForItsImages() async {
        let loads = PictureLoads()
        loads.begin()
        let late = await loads.finish(within: .milliseconds(120))
        XCTAssertFalse(late)
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            loads.end()
        }
        let done = await loads.finish(within: .seconds(10))
        XCTAssertTrue(done)
    }

    /// The tab picked on screen, and a very tall card whole rather than cut.
    @MainActor
    func testACardsPictureIsAsTheCardLooks() async throws {
        let card: [String: Any] = ["type": "composed", "title": "Plans", "sections": [
            ["id": "plans", "layout": "tabs", "items": [[String: Any]]()],
            ["in": "plans", "label": "Short", "items": [["kind": "text", "text": "One line"]]],
            ["in": "plans", "label": "Long", "items": (1...12).map { ["kind": "text", "text": "Line \($0)"] }],
        ]]
        func height(_ look: CardLook) async throws -> Int {
            let data = await CardPicture.png(of: card, as: look, in: EnvironmentValues())
            return try XCTUnwrap(try XCTUnwrap(data).withUnsafeBytes { UIImage(data: Data($0)) }?.cgImage).height
        }
        let first = try await height(CardLook())
        let second = try await height(CardLook(tabs: [0: 1]))
        XCTAssertGreaterThan(second, first + 200)

        // Biggest first, as its user sorted it: another picture of the same size.
        let table: [String: Any] = ["type": "composed", "title": "Sizes", "sections": [["items": [
            ["kind": "table", "table": ["columns": ["Size"], "rows": [["1"], ["8"]]]],
        ]]]]
        let asCame = await CardPicture.png(of: table, in: EnvironmentValues())
        let again = await CardPicture.png(of: table, in: EnvironmentValues())
        XCTAssertNotNil(asCame)
        XCTAssertEqual(asCame, again)
        let sorted = await CardPicture.png(of: table, as: CardLook(sorts: [[0, 0]: RichTableSort(column: 0, ascending: false)]), in: EnvironmentValues())
        XCTAssertNotNil(sorted)
        XCTAssertNotEqual(asCame, sorted)

        let buttons: [String: Any] = ["type": "composed", "title": "Go", "sections": [
            ["items": [["kind": "button", "label": "Site", "action": "open", "target": "https://example.com"]]],
        ]]
        let onlyButtons = await CardPicture.png(of: buttons, in: EnvironmentValues())
        XCTAssertNotNil(onlyButtons, "a card of buttons still has its title")

        XCTAssertEqual(CardPicture.fittingScale(CGSize(width: 480, height: 900)), 2)
        XCTAssertEqual(CardPicture.fittingScale(CGSize(width: 480, height: 16_000)), 1)
        XCTAssertEqual(try XCTUnwrap(CardPicture.fittingScale(CGSize(width: 1_600, height: 8_000))), 1.58, accuracy: 0.01)
        XCTAssertNil(CardPicture.fittingScale(CGSize(width: 4_000, height: 8_000)))
        XCTAssertNil(CardPicture.fittingScale(CGSize(width: 480, height: 40_000)))
        XCTAssertNil(CardPicture.fittingScale(CGSize(width: 480, height: 0)))
    }

    @MainActor
    func testABlockAsksOneAtATimeAndTheNewestWins() async throws {
        var asked: [String] = []
        let access = ReplyCardAccess { markup, isFinal in
            asked.append(markup)
            try? await Task.sleep(for: .milliseconds(60))
            return .card(ReplyCard(markup: markup, card: nil, markdown: markup))
        }
        let kept = ReplyCards()
        let model = ReplyCardModel(kept: kept)
        model.write("<Card>", isFinal: false, access: access)
        await waitUntil("the first is asked") { asked == ["<Card>"] }
        model.write("<Card><Text>a</Text>", isFinal: false, access: access)
        model.write("<Card><Text>a</Text></Card>", isFinal: true, access: access)
        await waitUntil("the whole card shows") { model.shown?.markdown == "<Card><Text>a</Text></Card>" }
        XCTAssertEqual(asked, ["<Card>", "<Card><Text>a</Text></Card>"])

        // The settled row starts from it, with nothing asked.
        let settled = ReplyCardModel(kept: kept)
        settled.write("<Card><Text>a</Text></Card>", isFinal: true, access: access)
        XCTAssertNotNil(settled.shown)
        XCTAssertEqual(asked.count, 2)
    }

    @MainActor
    func testABlockThatDrawsNothingShowsItsCodeOnceItsWhole() async {
        let access = ReplyCardAccess { _, _ in .nothing }
        let model = ReplyCardModel(kept: ReplyCards())
        model.write("<Card>", isFinal: false, access: access)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(model.drawsNothing, "more of it may")
        model.write("<Card></Card>", isFinal: true, access: access)
        await waitUntil("it says so") { model.drawsNothing }
        XCTAssertNil(model.shown)
    }

    // MARK: Saving a card's state (CardStateSaver)

    /// A host that records each save and answers as told; a save can be
    /// held open until the test lets it go.
    @MainActor
    private final class SavingHost {
        var saved: [String] = []
        var answers: [Bool] = []
        var holds = false
        private var held: [CheckedContinuation<Void, Never>] = []

        var access: RichCardStateAccess {
            RichCardStateAccess(read: { [:] }, save: { [weak self] body in
                guard let self else { return false }
                self.saved.append(body["key"] as? String ?? "")
                if self.holds { await withCheckedContinuation { self.held.append($0) } }
                return self.answers.isEmpty ? true : self.answers.removeFirst()
            })
        }

        func release() {
            holds = false
            held.forEach { $0.resume() }
            held = []
        }

        func waitFor(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
            for _ in 0..<200 where saved.count < count {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(saved.count, count, file: file, line: line)
        }
    }

    @MainActor
    func testACardsStateSavesOnlyWhatDiffersFromWhatsKept() async {
        let host = SavingHost()
        let saver = CardStateSaver(access: host.access, kept: "a")
        saver.want(["key": "a"], written: "a")
        saver.flush()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.saved, [], "the kept values aren't saved again")
        saver.want(["key": "b"], written: "b")
        saver.flush()
        await host.waitFor(1)
        XCTAssertEqual(host.saved, ["b"])
        // Back to the first values: now that differs from what's kept.
        saver.want(["key": "a"], written: "a")
        saver.flush()
        await host.waitFor(2)
        XCTAssertEqual(host.saved, ["b", "a"])
    }

    @MainActor
    func testACardsStateSavesOneAtATimeAndTheNewestLast() async {
        let host = SavingHost()
        host.holds = true
        let saver = CardStateSaver(access: host.access, kept: "a")
        saver.want(["key": "b"], written: "b")
        saver.flush()
        await host.waitFor(1)
        saver.want(["key": "c"], written: "c")
        saver.flush()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.saved, ["b"], "a second save waits for the first")
        host.release()
        await host.waitFor(2)
        XCTAssertEqual(host.saved, ["b", "c"])
    }

    @MainActor
    func testAFailedSaveGoesAgainOnTheNextFlushNotInALoop() async {
        let host = SavingHost()
        host.answers = [false]
        let saver = CardStateSaver(access: host.access, kept: "a")
        saver.want(["key": "b"], written: "b")
        saver.flush()
        await host.waitFor(1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(host.saved, ["b"], "a failed save isn't retried on its own")
        saver.flush()
        await host.waitFor(2)
        XCTAssertEqual(host.saved, ["b", "b"])
    }
}
