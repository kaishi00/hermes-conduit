//
//  SettingsSearchTests.swift
//  Conduit
//
//  Settings search (SettingsSearch.swift, docs/FEATURE_MAP.md Settings
//  search): which results a query finds and in what order, and which card a
//  page lands on. Which cards each page draws is checked on Linux
//  (scripts/tests/test_settings_search_index.py).
//

import Combine
import XCTest
@testable import Conduit

@MainActor
final class SettingsSearchTests: XCTestCase {
    private func result(_ label: String, place: [String] = ["Voice"], words: [String] = []) -> SettingsSearch.Result {
        SettingsSearch.Result(id: label + place.joined(), label: label, place: place, page: .voice, homeRow: nil, anchors: [label], words: words)
    }

    func testEveryWordMustMatchIgnoringCaseAndAccents() {
        let results = [
            result("Push to talk", place: ["Voice", "Conversation"]),
            result("Réglages avancés", place: ["Advanced"]),
            result("Theme", place: ["Appearance"]),
        ]
        XCTAssertEqual(SettingsSearch.search(results, query: "TALK conversation").map(\.label), ["Push to talk"])
        XCTAssertEqual(SettingsSearch.search(results, query: "reglages").map(\.label), ["Réglages avancés"])
        XCTAssertEqual(SettingsSearch.search(results, query: "talk theme").map(\.label), [])
        XCTAssertEqual(SettingsSearch.search(results, query: "   ").map(\.label), [])
    }

    /// The index is built once for what it's made of: a keystroke reuses it,
    /// another key builds it again, and it finds what the list does (issue 4581).
    func testTheIndexIsBuiltOnceForTheSameInputs() {
        let cache = SettingsSearch.IndexCache()
        var builds = 0
        let build = { () -> [SettingsSearch.Result] in
            builds += 1
            return [self.result("Push to talk", place: ["Voice", "Conversation"]), self.result("Réglages avancés", place: ["Advanced"])]
        }
        let first = cache.index(for: "en|dash|default", build: build)
        XCTAssertEqual(SettingsSearch.search(first, query: "talk").map(\.label), ["Push to talk"])
        let again = cache.index(for: "en|dash|default", build: build)
        XCTAssertEqual(SettingsSearch.search(again, query: "reglages").map(\.label), ["Réglages avancés"])
        XCTAssertEqual(builds, 1, "the same inputs: not built again")
        _ = cache.index(for: "fr|dash|default", build: build)
        XCTAssertEqual(builds, 2, "another language: built again")
    }

    // Issue 4581's review: a schema with as many fields but another choice
    // gets another key; the same schema read again keeps its key.
    func testTheSchemaKeyFollowsWhatTheSchemaSays() {
        let honcho: [String: Any] = ["fields": ["memory.provider": ["label": "Memory provider", "options": ["honcho"]]]]
        let other: [String: Any] = ["fields": ["memory.provider": ["label": "Memory provider", "options": ["other-provider"]]]]
        let again: [String: Any] = ["fields": ["memory.provider": ["options": ["honcho"], "label": "Memory provider"]]]
        XCTAssertNotEqual(SettingsSearch.schemaFingerprint(honcho), SettingsSearch.schemaFingerprint(other))
        XCTAssertEqual(SettingsSearch.schemaFingerprint(honcho), SettingsSearch.schemaFingerprint(again))
        XCTAssertEqual(SettingsSearch.schemaFingerprint(nil), "-")
    }

    // Issue 5553: a result says who its setting is for, as its card does,
    // and a synced preference is this device's own while sync is off.
    func testAResultSaysWhoItsSettingIsFor() throws {
        // English, whatever the device's language: labels are looked up by it.
        let language = UserDefaults.standard.object(forKey: AppLanguageStore.defaultsKey)
        UserDefaults.standard.set(AppLanguage.source.rawValue, forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.set(language, forKey: AppLanguageStore.defaultsKey) }
        func scopes(_ page: SettingsDestination, syncs: Bool) throws -> SettingsScopes {
            try XCTUnwrap(SettingsScopes(page, profileName: "Furina", syncs: syncs))
        }
        let titles: [SettingsDestination: String] = [.chat: "Chat", .voice: "Voice"]
        let on = SettingsSearch.cardResults(pageTitles: titles, scopes: [.chat: try scopes(.chat, syncs: true), .voice: try scopes(.voice, syncs: true)])
        func scope(_ label: String, _ page: SettingsDestination, in results: [SettingsSearch.Result]) -> String? {
            results.first { $0.label == label && $0.page == page }?.scope
        }
        XCTAssertEqual(scope("Reply speed", .chat, in: on), "This device only")
        XCTAssertEqual(scope("Messages during a response", .chat, in: on), "This profile · Furina")
        XCTAssertEqual(scope("Return key sends", .chat, in: on), "Synced across devices")
        // A card on a page a row opens is for what the row's card is.
        XCTAssertEqual(scope("Suggest replies", .chat, in: on), "This device only")
        XCTAssertEqual(scope("Animate the call orb", .voice, in: on), "Synced across devices")
        XCTAssertEqual(scope("Talk over Hermes on the speaker", .voice, in: on), "This profile, synced across devices · Furina")
        XCTAssertNil(scope("Speaks with", .voice, in: on), "what's picked moves it, which a result can't know")
        let off = SettingsSearch.cardResults(pageTitles: titles, scopes: [.chat: try scopes(.chat, syncs: false)])
        XCTAssertEqual(scope("Return key sends", .chat, in: off), "This device only")
        XCTAssertNil(scope("Animate the call orb", .voice, in: off), "no scopes given for the page")
    }

    // Issue 5553: a card says its scope only where it isn't the page's, a
    // row only where it isn't its card's.
    func testACardSaysItsScopeOnlyWhenItDiffers() throws {
        let on = try XCTUnwrap(SettingsScopes(.chat, profileName: "Furina", syncs: true))
        XCTAssertNil(on.card("Reply speed"))
        XCTAssertEqual(on.card("Keyboard"), .synced)
        let off = try XCTUnwrap(SettingsScopes(.chat, profileName: "Furina", syncs: false))
        XCTAssertNil(off.card("Keyboard"))
        XCTAssertEqual(off.card("During a response"), .profile)
        let voice = try XCTUnwrap(SettingsScopes(.voice, profileName: "Furina", syncs: true))
        XCTAssertEqual(voice.row("Custom words", in: "Dictation"), .host)
        XCTAssertNil(voice.row("Engine", in: "Dictation"))
        XCTAssertNil(SettingsScopes(.usage, profileName: "Furina", syncs: true))
        // What's picked moves a row, and a scope known at run time is said
        // only where it isn't the page's.
        XCTAssertEqual(voice.row("Speaking voice", in: "Read Aloud"), .profile)
        XCTAssertEqual(voice.row("Speaking voice", in: "Read Aloud", as: .profileSynced), .profileSynced)
        XCTAssertEqual(voice.row("Custom words", in: "Dictation", as: .device), .device)
        let dashboards = try XCTUnwrap(SettingsScopes(.savedDashboards, profileName: "Furina", syncs: true))
        XCTAssertEqual(dashboards.own(.synced), .synced)
        let alone = try XCTUnwrap(SettingsScopes(.savedDashboards, profileName: "Furina", syncs: false))
        XCTAssertNil(alone.own(.synced))
    }

    // With sync off, a page whose only difference was a synced card is all
    // this device's.
    func testAPageIsUniformByWhatItsScopesComeTo() throws {
        XCTAssertFalse(try XCTUnwrap(SettingsScopes(.carPlayWatch, profileName: "Furina", syncs: true)).isUniform)
        XCTAssertTrue(try XCTUnwrap(SettingsScopes(.carPlayWatch, profileName: "Furina", syncs: false)).isUniform)
        XCTAssertFalse(try XCTUnwrap(SettingsScopes(.appearance, profileName: "Furina", syncs: false)).isUniform, "the pet is the profile's")
    }

    func testLabelsStartingWithTheQueryComeFirst() {
        let results = [
            result("Ask before sending to Hermes", words: ["wake"]),
            result("Listen for a wake phrase"),
            result("Wake phrase"),
            result("Awakens"),
        ]
        XCTAssertEqual(
            SettingsSearch.search(results, query: "wake").map(\.label),
            ["Wake phrase", "Listen for a wake phrase", "Awakens", "Ask before sending to Hermes"]
        )
    }

    func testQuoteMarksEndALabelWord() {
        let results = [
            result("Undo items"),
            result("Where \"Do it\" opens"),
        ]
        XCTAssertEqual(SettingsSearch.search(results, query: "do").map(\.label), ["Where \"Do it\" opens", "Undo items"])
    }

    func testTheSameRowIsListedOnce() {
        let row = result("Speed")
        XCTAssertEqual(SettingsSearch.search([row, row], query: "speed").count, 1)
    }

    func testCardResultsListRowsUnderTheirCardOnPagesHomeShows() {
        let results = SettingsSearch.cardResults(pageTitles: [.voice: "Voice"])
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.page == .voice && $0.place.first == "Voice" })
        // A row lands on its card, then the card that changes what Voice
        // draws (another voice mode's cards).
        let pushToTalk = results.first { $0.label == AppLocalization.string("Push to talk") }
        XCTAssertEqual(pushToTalk?.anchors.first, AppLocalization.string("Classic"))
        XCTAssertEqual(pushToTalk?.anchors.last, AppLocalization.string("Voice mode"))
        XCTAssertTrue(SettingsSearch.cardResults(pageTitles: [:]).isEmpty)
    }

    /// A section the page doesn't draw (Guests without the guests plugin) isn't in search.
    func testACardThePageDoesntDrawIsLeftOut() {
        let shown = SettingsSearch.cardResults(pageTitles: [.people: "Multiplayer"])
        XCTAssertTrue(shown.contains { $0.label == AppLocalization.string("Guests", table: .rooms) })
        let hidden = SettingsSearch.cardResults(pageTitles: [.people: "Multiplayer"], excluding: [.key("Guests", .rooms)])
        XCTAssertFalse(hidden.contains { $0.label == AppLocalization.string("Guests", table: .rooms) })
        XCTAssertTrue(hidden.contains { $0.label == AppLocalization.string("Shared with you", table: .rooms) })
    }

    /// Gmail's setting is found on the Chat page, as this device's own, and
    /// left out where the page doesn't draw it (a Mac).
    func testGmailsSettingIsFoundUnlessLeftOut() throws {
        let scopes = try XCTUnwrap(SettingsScopes(.chat, profileName: "Furina", syncs: true))
        let shown = SettingsSearch.cardResults(pageTitles: [.chat: "Chat"], scopes: [.chat: scopes])
        let row = AppLocalization.string("Open conversations in the Gmail app", table: .settings)
        let found = SettingsSearch.search(shown, query: "gmail")
        XCTAssertEqual(found.first { $0.label == row }?.page, .chat)
        XCTAssertEqual(found.first { $0.label == row }?.scope, AppLocalization.string("This device only"))
        let hidden = SettingsSearch.cardResults(pageTitles: [.chat: "Chat"], excluding: [.key("Gmail", .settings)])
        XCTAssertFalse(hidden.contains { $0.label == row || $0.label == AppLocalization.string("Gmail", table: .settings) })
        XCTAssertTrue(hidden.contains { $0.label == AppLocalization.string("Long replies", table: .settings) })
    }

    func testARowIsFoundByTheChoicesItsPickerOffers() {
        let results = SettingsSearch.cardResults(pageTitles: [.appearance: "Appearance"])
        let found = SettingsSearch.search(results, query: AppLocalization.string("Dark"))
        XCTAssertTrue(found.contains { $0.label == AppLocalization.string("Theme") && $0.page == .appearance })
    }

    func testLandingTakesTheSettingAsSoonAsItIsDrawn() {
        let landing = SettingsLanding(page: .voice, anchors: ["Wake phrase", "Voice mode"])
        landing.drew("Voice mode")
        XCTAssertNil(landing.target)
        landing.drew("Wake phrase")
        XCTAssertEqual(landing.target, "Wake phrase")
        XCTAssertTrue(landing.claim("Wake phrase"))
        XCTAssertFalse(landing.claim("Wake phrase"), "a title drawn twice is marked once")
    }

    func testLandingFallsBackOnceThePageStopsDrawing() async throws {
        let landing = SettingsLanding(page: .voice, anchors: ["Wake phrase", "Voice mode"])
        landing.drew("Voice mode")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(landing.target, "Voice mode")
        XCTAssertTrue(landing.claim("Voice mode"))
        // Hermes' answer brings the setting itself a moment later.
        landing.drew("Wake phrase")
        XCTAssertEqual(landing.target, "Wake phrase")
        XCTAssertTrue(landing.claim("Wake phrase"))
    }

    func testAViewWatchingTheTargetClaimsAFallbackAsItIsSent() async throws {
        // The anchor claims from `$target`, which sends before storing.
        let landing = SettingsLanding(page: .voice, anchors: ["Wake phrase", "Voice mode"])
        var claimed: [String] = []
        let watching = landing.$target.sink { target in
            if target == "Voice mode", landing.claim("Voice mode", published: target) { claimed.append("Voice mode") }
        }
        landing.drew("Voice mode")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(claimed, ["Voice mode"])
        watching.cancel()
    }

    func testFieldsFollowThisHermesSchemaAndThePagesOwnChoices() {
        let checkpoints = ProfileSettingField(key: "checkpoints.enabled", label: "File checkpoints", help: "", control: .toggle(defaultValue: false), requiresSchema: true)
        let backend = ProfileSettingField(key: "memory.provider", label: "Memory provider", help: "", control: .options([], defaultValue: ""))
        let personality = ProfileSettingField(key: "display.personality", label: "Personality", help: "", control: .options([], defaultValue: ""))
        let schema = ProfileConfigSchema(fields: ["memory.provider": .init(type: "select", options: ["honcho"])])
        let cards = SettingsSearch.shown([SettingsSearch.FieldCard(title: "Card", fields: [checkpoints, backend, personality], extraChoices: ["display.personality": ["pirate"]])], schema: schema)
        let results = SettingsSearch.fieldResults(page: .memory, pageTitle: "Memory", sections: cards)
        // A field this Hermes lacks is left out, as its page leaves it out.
        XCTAssertEqual(results.map(\.label), ["Memory provider", "Personality"])
        // Choices the schema reports, and the page's own, find their field.
        XCTAssertEqual(SettingsSearch.search(results, query: "honcho").map(\.label), ["Memory provider"])
        XCTAssertEqual(SettingsSearch.search(results, query: "pirate").map(\.label), ["Personality"])
        // No schema kept: every field, as the page shows them all.
        XCTAssertEqual(SettingsSearch.shown([SettingsSearch.FieldCard(title: nil, fields: [checkpoints])], schema: ProfileConfigSchema())[0].fields.count, 1)
    }

    func testVoicesPushedPagesAreRowsOnTheCardThatOpensThem() {
        let results = SettingsSearch.cardResults(pageTitles: [.voice: "Voice"])
        // Speaks with is a row on Classic, landing there, then on Voice mode.
        let speaksWith = results.first { $0.label == AppLocalization.string("Speaks with") }
        XCTAssertEqual(speaksWith?.anchors, [AppLocalization.string("Classic"), AppLocalization.string("Voice mode")])
        // The page it pushes has no cards of its own, and Voice has no Advanced fold.
        XCTAssertFalse(results.contains { $0.label == AppLocalization.string("Speech to text", table: .voice) })
        XCTAssertFalse(results.contains { $0.anchors.contains(AppLocalization.string("Advanced")) })
    }

    func testACardTitledLikeAnotherOnItsPageLandsOnTheCardsAroundIt() {
        let results = SettingsSearch.cardResults(pageTitles: [.model: "Models"])
        let models = AppLocalization.string("Models", table: .settings)
        let providers = AppLocalization.string("Providers", table: .settings)
        let endpoint = AppLocalization.string("Custom endpoint")
        let modelCards = results.filter { $0.id.hasPrefix("card:") && $0.label == models }
        // The Providers card's Models lands on Providers; the endpoint's on
        // Custom endpoint, the card that opens it, then Providers.
        XCTAssertEqual(modelCards.first { $0.place.count == 2 }?.anchors, [providers])
        XCTAssertEqual(modelCards.first { $0.place.count == 3 }?.anchors, [endpoint, providers])
        // A shared title on a card with nothing around it keeps its own.
        let helper = AppLocalization.string("Helper models", table: .bots)
        let outerHelper = results.first { $0.id.hasPrefix("card:") && $0.label == helper && $0.place.count == 1 }
        XCTAssertEqual(outerHelper?.anchors.first, helper)
    }

    func testEveryBuiltInPersonalityHasItsShownName() {
        for value in ChatSettingsDetail.builtInPersonalities {
            XCTAssertNotNil(ProfileConfigValueDisplay.optionValueDisplay["display.personality"]?[value], value)
        }
    }
}
