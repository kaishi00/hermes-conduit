import XCTest
@testable import Conduit

@MainActor
final class BotModeTests: XCTestCase {
    // MARK: - profiles.list decoding

    func testRosterDecoderExtractsBotFieldsFromProfilesListPayload() throws {
        let payload: [String: AnyCodable] = [
            "profiles": .array([
                .object([
                    "name": .string("atlas"),
                    "display_name": .string("Atlas"),
                    "description": .string("Research agent"),
                    "model": .string("hermes-4"),
                    "provider": .string("nous"),
                    "is_default": .bool(false),
                    "has_avatar": .bool(true),
                    "ui_meta": .object([
                        "hermes-bots": .object([
                            "title": .string("Scout"),
                            "pinned": .bool(true),
                            "hidden": .bool(false),
                            "color": .string("teal")
                        ])
                    ]),
                    "canonical_session": .object([
                        "id": .string("stored-1"),
                        "resolved_id": .string("runtime-1"),
                        "last_active": .number(1_700_000_000),
                        "preview": .string("Working on it")
                    ]),
                    "last_session": .object([
                        "last_active": .number(1_700_000_500),
                        "preview": .string("Newest human chat")
                    ])
                ])
            ]),
            "bot_mode_protocol": .bool(true)
        ]

        let snapshot = try XCTUnwrap(BotRosterDecoder.decode(.object(payload)))

        XCTAssertTrue(snapshot.supportsBotProtocol)
        XCTAssertEqual(snapshot.bots.count, 1)
        let bot = try XCTUnwrap(snapshot.bots.first)
        XCTAssertEqual(bot.name, "atlas")
        XCTAssertEqual(bot.displayLabel, "Scout", "the customized bot title outranks the profile display name")
        XCTAssertEqual(bot.profileDescription, "Research agent")
        XCTAssertEqual(bot.model, "hermes-4")
        XCTAssertTrue(bot.hasAvatar)
        XCTAssertTrue(bot.isPinned)
        XCTAssertEqual(bot.canonicalSession?.id, "stored-1")
        XCTAssertEqual(bot.canonicalSession?.resolvedID, "runtime-1")
        XCTAssertEqual(bot.canonicalSession?.preview, "Working on it")
        XCTAssertEqual(bot.lastActive, 1_700_000_500)
    }

    func testRosterDecodeFallsBackToDisplayNameAndToleratesMissingCanonical() throws {
        let payload: [String: AnyCodable] = [
            "profiles": .array([
                .object([
                    "name": .string("default"),
                    "display_name": .string("Default Profile")
                ])
            ])
        ]

        let snapshot = try XCTUnwrap(BotRosterDecoder.decode(.object(payload)))

        XCTAssertFalse(snapshot.supportsBotProtocol, "an older gateway omits the protocol flag")
        let bot = try XCTUnwrap(snapshot.bots.first)
        XCTAssertEqual(bot.displayLabel, "Default Profile")
        XCTAssertNil(bot.canonicalSession)
        XCTAssertEqual(makeBot(name: "atlas").displayLabel, "Atlas", "unnamed, or named only by its id: capitalized, as everywhere in Conduit")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "atlas", label: nil, sessionID: "s1")), "Atlas",
                       "a restored Bot Chat without a label names its bot as displayLabel does")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "atlas", label: "atlas", sessionID: "s1")), "Atlas",
                       "and so does one saved with the id as its label")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "atlas", label: "Scout", sessionID: "s1")), "Scout")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "atlas", label: "ATLAS", sessionID: "s1")), "ATLAS",
                       "a title that only recases the id is still the bot's title")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "default", label: "Default", sessionID: "s1")), "Hermes",
                       "the main bot's label saved before #1457 gives way to its Conduit name")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "default", label: nil, sessionID: "s1"), mainName: "Jarvis"), "Jarvis")
        XCTAssertEqual(AppState.botConversationTitle(for: .bot(botName: "default", label: "Muse", sessionID: "s1"), mainName: "Jarvis"), "Jarvis",
                       "a label saved before the main bot was renamed gives way too")
    }

    func testRosterDecodeRejectsNonProfilesEnvelope() {
        XCTAssertNil(BotRosterDecoder.decode(.object(["error": .string("nope")])))
    }

    func testDisplayOrderPinsFirstThenSortsByActivityThenName() {
        let pinned = makeBot(name: "pinned", pinned: true, canonicalLastActive: 10)
        let fresh = makeBot(name: "fresh", canonicalLastActive: 500)
        let older = makeBot(name: "older", canonicalLastActive: 100)
        let plainA = makeBot(name: "aaa", lastActive: 5)
        let plainB = makeBot(name: "bbb", lastActive: 5)

        let ordered = BotProfile.displayOrder([plainB, plainA, older, fresh, pinned])

        XCTAssertEqual(ordered.map(\.name), ["pinned", "fresh", "older", "aaa", "bbb"])
    }

    // MARK: - canonical-chat lookup rows

    func testLookupRowMatchesCanonicalTitleThroughRootTitlePrecedence() {
        XCTAssertTrue(BotChatLookupRow(id: "s1", title: "Bot Chat").isCanonicalTitle())
        XCTAssertTrue(
            BotChatLookupRow(id: "s1", title: "Drifted", rootTitle: "Bot Chat").isCanonicalTitle(),
            "the durable lineage-root title wins over the listing title"
        )
        XCTAssertFalse(BotChatLookupRow(id: "s1", title: "Project planning").isCanonicalTitle())
        XCTAssertFalse(
            BotChatLookupRow(id: "s1", rootTitle: "Project planning").isCanonicalTitle(),
            "a plain-title match must not override a different root title"
        )
    }

    func testLookupRowResumeTargetPrefersResolvedTip() {
        XCTAssertEqual(BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1").resumeTargetID, "runtime-1")
        XCTAssertEqual(BotChatLookupRow(id: "stored-1").resumeTargetID, "stored-1")
        XCTAssertEqual(BotChatLookupRow(id: "stored-1", resolvedID: "  ").resumeTargetID, "stored-1")
    }

    // MARK: - fail-closed resolution

    func testResolverOpensExistingCanonicalChatWithLineageTip() throws {
        let rows = [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]

        let resolution = BotChatResolver.resolve(rows: rows, rosterCanonicalID: "stored-1")

        XCTAssertEqual(
            try resolution.get(),
            .openExisting(registryID: "stored-1", resumeID: "runtime-1")
        )
    }

    func testResolverCreatesOnlyOnConfirmedAbsence() throws {
        let resolution = BotChatResolver.resolve(rows: [], rosterCanonicalID: nil)

        XCTAssertEqual(try resolution.get(), .create)
    }

    func testResolverFailsClosedWhenEmptyLookupContradictsRosterCanonical() {
        // The roster positively confirms this profile HAD a canonical chat;
        // an empty lookup answer is unconfirmed absence (a mid-restart
        // profile backend can answer successfully and empty). Minting here
        // is the forever-chat fork.
        let resolution = BotChatResolver.resolve(rows: [], rosterCanonicalID: "stored-1")

        XCTAssertEqual(resolution, .failure(.unconfirmedAbsence))
    }

    func testResolverFailsClosedWhenLookupFindsOnlyForeignTitles() {
        let rows = [BotChatLookupRow(id: "stored-9", title: "Bot Chatty")]

        let resolution = BotChatResolver.resolve(rows: rows, rosterCanonicalID: "stored-1")

        XCTAssertEqual(resolution, .failure(.unconfirmedAbsence))
    }

    func testResolverCreatesWhenTheHostItselfSaidNotFound() throws {
        // A title lookup answered not_found is the host saying no chat is
        // there to open, even beside an older roster pointer: create the
        // one hidden chat instead of refusing the open.
        let resolution = BotChatResolver.resolve(
            rows: [],
            rosterCanonicalID: "stored-stale",
            lookupConfirmedMissing: true
        )

        XCTAssertEqual(try resolution.get(), .create)
    }

    // MARK: - adopt-before-mint classification

    func testTitleCollisionClassifierMatchesGatewayRejection() {
        XCTAssertTrue(BotChatTitleCollision.isError(RpcError(code: 4022, message: "Title 'Bot Chat' is already in use by session x")))
        XCTAssertTrue(BotChatTitleCollision.isError(RpcError(code: 5000, message: "Title 'Bot Chat' is already in use by session x")))
        XCTAssertFalse(BotChatTitleCollision.isError(RpcError(code: 5000, message: "database is locked")))
        XCTAssertFalse(BotChatTitleCollision.isError(RpcError(code: -32601, message: "unknown method")))
    }

    // MARK: - gateway missing-method classification

    func testMissingMethodClassifierCoversProfilesListGap() {
        XCTAssertTrue(HermesClient.isMissingRPCMethod(RpcError(code: -32601, message: "unknown method")))
        XCTAssertTrue(HermesClient.isMissingRPCMethod(RpcError(code: nil, message: "method not found")))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(RpcError(code: 4001, message: "session not found")))
        XCTAssertFalse(HermesClient.isMissingRPCMethod(RpcError(code: 5000, message: "state.db is locked")))
    }

    // MARK: - sessions-list hygiene

    func testHygieneHidesCanonicalRegistryAndTipRows() {
        let bot = makeBot(name: "atlas", canonicalID: "stored-1", resolvedID: "runtime-1")
        let registryRow = makeSessionSummary(id: "stored-1", title: "Bot Chat")
        let tipRow = makeSessionSummary(id: "runtime-1", title: "Bot Chat", storedID: "stored-1")
        let titledStaleRow = makeSessionSummary(id: "stray-1", title: "Bot Chat", profile: "atlas")

        XCTAssertTrue(BotChatHygiene.isCanonicalBotChatRow(registryRow, roster: [bot]))
        XCTAssertTrue(BotChatHygiene.isCanonicalBotChatRow(tipRow, roster: [bot]))
        XCTAssertTrue(BotChatHygiene.isCanonicalBotChatRow(titledStaleRow, roster: [bot]))
    }

    func testHygieneNeverHidesOrdinarySessions() {
        let bot = makeBot(name: "atlas", canonicalID: "stored-1", resolvedID: "runtime-1")
        // A user conversation that merely shares the canonical title on the
        // dashboard profile stays visible: hidden + exact title is the
        // canonical discriminator, the title alone is not.
        let dashboardTitled = makeSessionSummary(id: "user-1", title: "Bot Chat", profile: "default")
        // An ordinary bot-profile session with a different title is a real
        // conversation and stays visible.
        let botProfileSession = makeSessionSummary(id: "bot-work-1", title: "Project planning", profile: "atlas")
        // A session matching nothing is untouched.
        let unrelated = makeSessionSummary(id: "user-2", title: "Groceries")

        XCTAssertFalse(BotChatHygiene.isCanonicalBotChatRow(dashboardTitled, roster: [bot]))
        XCTAssertFalse(BotChatHygiene.isCanonicalBotChatRow(botProfileSession, roster: [bot]))
        XCTAssertFalse(BotChatHygiene.isCanonicalBotChatRow(unrelated, roster: [bot]))
    }

    /// desktop#2586: Hermes' title says which row is a Bot Chat. An untitled
    /// one shows its first message there, and one that opens with those
    /// words stays in Chats and can be resumed like any other.
    func testAnUntitledChatOpeningWithTheWordsBotChatIsAnOrdinaryChat() throws {
        let bot = makeBot(name: "atlas", canonicalID: "stored-1", resolvedID: "runtime-1")
        let rows = MessageNormalizer.normalizeSessions(.array([
            .object(["id": .string("untitled"), "title": .null, "preview": .string("Bot Chat"), "profile": .string("atlas")]),
            .object(["id": .string("titled"), "title": .string("Bot Chat"), "preview": .string("Morning"), "profile": .string("atlas")])
        ]), profile: "default")
        XCTAssertEqual(rows.map(\.title), ["Bot Chat", "Bot Chat"], "both read the same in the list")
        XCTAssertEqual(rows.map { BotChatHygiene.isCanonicalBotChatRow($0, roster: [bot]) }, [false, true])
        XCTAssertEqual(rows.map(BotChatHygiene.isReservedCanonicalTitleRow), [false, true])
        XCTAssertEqual(BotChatHygiene.ordinaryResumeCandidates(rows, roster: [bot]).map(\.id), ["untitled"])

        // It stays so in the saved list, and a name given to it counts.
        var kept = try JSONDecoder().decode(SessionSummary.self, from: JSONEncoder().encode(try XCTUnwrap(rows.first)))
        XCTAssertFalse(BotChatHygiene.isReservedCanonicalTitleRow(kept))
        kept.rename(to: "Bot Chat")
        XCTAssertTrue(BotChatHygiene.isReservedCanonicalTitleRow(kept))
    }

    /// A return to the app reads the chat back: the composer is off only
    /// until that's done, so the chat's voice button keeps its look through
    /// a short one rather than blink.
    func testTheComposerWaitsForAResyncOnlyWhileTheChatIsReadBack() {
        let appState = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations()).appState
        for state in [TurnState.synchronizing, .reconnecting] {
            appState.turnState = state
            XCTAssertFalse(appState.composerIsEnabled, "\(state)")
            XCTAssertTrue(appState.composerWaitsForResync, "\(state)")
        }
        for state in [TurnState.idle, .running, .unsupportedGateway] {
            appState.turnState = state
            XCTAssertFalse(appState.composerWaitsForResync, "\(state)")
        }
        appState.turnState = .synchronizing
        appState.isRewindingTurns = true
        XCTAssertFalse(appState.composerWaitsForResync, "A rewind keeps it off past the resync")
    }

    /// A bot renamed in Edit Bot (or the Profiles sheet) goes by that name
    /// everywhere Conduit names the profile, not only in Bots (#1409).
    func testABotTitleNamesItsProfileEverywhere() async {
        var roster = [
            makeBot(name: "default", botTitle: "Muse"),
            makeBot(name: "atlas", botTitle: "Atlas Prime")
        ]
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in BotRosterSnapshot(bots: roster, supportsBotProtocol: true) }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas Prime")
        XCTAssertEqual(harness.appState.profileDisplayName("default"), "Muse", "A main profile with no Conduit name goes by its bot's")
        XCTAssertEqual(mainBotLabel(harness.appState), "Muse")

        harness.appState.saveDefaultProfileName("Home")
        XCTAssertEqual(harness.appState.profileDisplayName("default"), "Home", "The Conduit name wins for the main profile")
        XCTAssertEqual(mainBotLabel(harness.appState), "Home", "Bots, rooms and the widget call the main bot what Conduit does")

        // A profile listing that only knows `display_name` doesn't undo it.
        harness.appState.adoptProfileHermesNames([(profile: "atlas", displayName: "Atlas")])
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas Prime")

        roster = [makeBot(name: "default"), makeBot(name: "atlas")]
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas", "No title and no display name: the id")
        harness.appState.adoptProfileHermesNames([(profile: "atlas", displayName: "Atlas Hermes")])
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas Hermes", "No title: the display name")
        XCTAssertEqual(harness.appState.profileDisplayName("default"), "Home")
        XCTAssertEqual(mainBotLabel(harness.appState), "Home", "A roster that answers again keeps it")

        // Renaming the main profile sets its Conduit name.
        let failure = await harness.appState.renameProfile("default", to: "Studio")
        XCTAssertNil(failure)
        XCTAssertEqual(harness.appState.profileDisplayName("default"), "Studio")
        XCTAssertEqual(mainBotLabel(harness.appState), "Studio")
        XCTAssertEqual(harness.appState.botRoster.first(where: { $0.name == "atlas" })?.displayLabel, "Atlas", "Only the main bot")
    }

    /// A Watch call's requests go to the bot's Bot Chat found as the Bots
    /// screen finds it: the roster's confirmed chat breaks a tie between
    /// legacy forks, matched by profile however it's spelled (issue 4309).
    func testAWatchCallFindsTheBotChatTheRosterConfirms() async {
        var rows = [
            BotChatLookupRow(id: "fork-a", title: BotMode.canonicalChatTitle),
            BotChatLookupRow(id: "fork-b", resolvedID: "fork-b-tip", title: BotMode.canonicalChatTitle)
        ]
        var asked: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in BotRosterSnapshot(bots: [self.makeBot(name: "raiden", canonicalID: "fork-b")], supportsBotProtocol: true) },
            findBotChat: { _, profile in
                asked.append(profile)
                return rows
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()

        let found = await harness.appState.watchCallBotChat(profile: "Raiden ")
        XCTAssertEqual(found?.runtimeSessionID, "fork-b-tip", "the roster's fork, at its tip")
        XCTAssertEqual(found?.title, BotMode.canonicalChatTitle)
        XCTAssertEqual(asked, ["Raiden "])

        rows = [BotChatLookupRow(id: "watch-call", title: "Watch call")]
        let none = await harness.appState.watchCallBotChat(profile: "raiden")
        XCTAssertNil(none, "no Bot Chat: the call makes a chat of its own, never the bot's")
    }

    /// The main bot nobody named reads "Hermes" in Bots, as everywhere else
    /// in Conduit, not "Default" (Eric 2026-10-28).
    func testAnUnnamedMainBotIsHermes() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in BotRosterSnapshot(bots: [self.makeBot(name: "default")], supportsBotProtocol: true) }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(mainBotLabel(harness.appState), "Hermes")
        XCTAssertEqual(makeBot(name: "default").displayLabel, "Default", "A bot off the roster keeps its own label")
    }

    private func mainBotLabel(_ appState: AppState) -> String? {
        appState.botRoster.first(where: { BotManagement.isDefaultProfile($0.name) })?.displayLabel
    }

    /// On a gateway without bot looks a rename stays on the device and names
    /// the profile until the roster says the gateway keeps bot looks; the
    /// name already shown writes nothing (#1409).
    func testADeviceNameNamesAProfileOnlyWithoutBotLooks() async {
        var unsupported = true
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                if unsupported { throw RpcError(code: -32601, message: "unknown method") }
                return BotRosterSnapshot(bots: [self.makeBot(name: "atlas", botTitle: "Atlas Prime")], supportsBotProtocol: true)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .gatewayUnsupported)

        let unchanged = await harness.appState.renameProfile("atlas", to: "Atlas")
        XCTAssertNil(unchanged)
        XCTAssertTrue(harness.appState.profileDeviceNames.isEmpty, "Saving the name shown writes nothing")

        let renamed = await harness.appState.renameProfile("atlas", to: "Atlas Local")
        XCTAssertNil(renamed)
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas Local")
        harness.appState.profiles = ["default", "atlas"]
        XCTAssertEqual(harness.appState.voiceJobProfileTarget(named: "atlas local"), .other("atlas"), "A spoken job reaches a profile by its device name")
        XCTAssertTrue(harness.appState.watchJobProfileNames().contains { $0.profile == "atlas" && $0.names == ["Atlas Local"] })

        unsupported = false
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertEqual(harness.appState.profileDisplayName("atlas"), "Atlas Prime", "Bot looks: the title names it")
        XCTAssertNil(harness.appState.profileDeviceNames["atlas"], "A roster that answers drops device names, so they can't come back offline")

        let unlisted = await harness.appState.renameProfile("ghost", to: "Ghost Writer")
        XCTAssertEqual(unlisted, AppLocalization.string("The name was not saved."), "A profile the roster doesn't list has nowhere to keep a name")
        XCTAssertNil(harness.appState.profileDeviceNames["ghost"])
    }

    func testActiveProfileSessionsProjectionDropsCanonicalButKeepsCatalog() async {
        let bot = makeBot(name: "atlas", canonicalID: "stored-1")
        let canonicalRow = makeSessionSummary(id: "stored-1", title: "Bot Chat")
        let ordinaryRow = makeSessionSummary(id: "ordinary", title: "Design review")

        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                BotRosterSnapshot(bots: [bot], supportsBotProtocol: true)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [canonicalRow, ordinaryRow]

        // Seeding the roster through the probe path must project the
        // canonical row out of the Sessions list...
        await harness.appState.refreshBotRoster()

        XCTAssertEqual(harness.appState.botRoster.map(\.name), ["atlas"])
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["ordinary"])
        // ...while the identity machinery's catalog still sees the row:
        // the filter is presentation hygiene, never discovery.
        XCTAssertEqual(harness.appState.sessions.map(\.id), ["stored-1", "ordinary"])
    }

    // MARK: - open flow: fail-closed and identity semantics

    func testLookupFailureDoesNotCreateAndSurfacesRetryError() async {
        var createCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            findBotChat: { _, _ in
                throw RpcError(code: 5000, message: "state.db is locked")
            },
            createBotChat: { _, _ in
                createCalls += 1
                return ("runtime-x", nil)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        let opened = await harness.appState.openBotChat(for: bot)

        XCTAssertFalse(opened)
        XCTAssertEqual(createCalls, 0, "a failed registry lookup must never mint a chat")
        XCTAssertNil(harness.appState.activeSessionId)
        XCTAssertNotNil(harness.appState.errorMessage)
        XCTAssertEqual(harness.appState.botModePhase, .idle, "an ordinary lookup failure is not a gateway gap")
    }

    func testNotFoundLookupCreatesCanonicalChat() async throws {
        var created = 0
        var titled = 0
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    storedSessionId: "stored-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                throw RpcError(code: 4001, message: "not_found", reason: "not_found")
            },
            createBotChat: { _, _ in
                created += 1
                return ("runtime-new", "stored-new")
            },
            titleBotChat: { _, _, _, _ in titled += 1 }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // A stale roster pointer (an empty Bot Chat row the host let go)
        // must not turn the host's clear not_found into a refusal.
        let bot = makeBot(name: "atlas", canonicalID: "stored-stale")

        let opened = await harness.appState.openBotChat(for: bot)

        XCTAssertTrue(opened, "a never-spoken bot's not_found lookup creates its Bot Chat")
        XCTAssertEqual(created, 1)
        XCTAssertEqual(titled, 1)
        XCTAssertEqual(resumedIDs, ["stored-new"], "the created chat opens by its stored id")
        XCTAssertEqual(resumeProfiles, ["atlas"], "the resume rides the bot's profile")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testMissingMethodLookupMarksGatewayUnsupportedWithoutCreating() async {
        var createCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            findBotChat: { _, _ in
                throw RpcError(code: -32601, message: "unknown method")
            },
            createBotChat: { _, _ in
                createCalls += 1
                return ("runtime-x", nil)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        let opened = await harness.appState.openBotChat(for: bot)

        XCTAssertFalse(opened)
        XCTAssertEqual(createCalls, 0)
        XCTAssertEqual(harness.appState.botModePhase, .gatewayUnsupported)
    }

    func testUnconfirmedAbsenceRefusesToCreate() async throws {
        var createCalls = 0
        let rosterBot = makeBot(name: "atlas", canonicalID: "stored-1")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                BotRosterSnapshot(bots: [rosterBot], supportsBotProtocol: true)
            },
            findBotChat: { _, _ in [] },
            createBotChat: { _, _ in
                createCalls += 1
                return ("runtime-x", nil)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        let bot = try XCTUnwrap(harness.appState.botRoster.first)

        let opened = await harness.appState.openBotChat(for: bot)

        XCTAssertFalse(opened)
        XCTAssertEqual(createCalls, 0, "empty lookup while the roster confirms a canonical chat must not mint")
        XCTAssertNotNil(harness.appState.errorMessage)
    }

    func testExistingCanonicalOpensResolvedTipThroughOrdinaryResume() async {
        var created = 0
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            },
            createBotChat: { _, _ in
                created += 1
                return ("runtime-x", nil)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(created, 0)
        XCTAssertEqual(resumedIDs, ["runtime-1"], "the open addresses the compression-lineage tip")
        XCTAssertEqual(resumeProfiles, ["atlas"], "the resume rides the BOT profile, never the dashboard scope")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Atlas", "the bot's display label titles the chat")
        XCTAssertNil(harness.appState.errorMessage)
    }

    // MARK: - Conversation agent identity

    /// The agent identity the open conversation presents (its header, the
    /// working line, the composer placeholder): the OWNING bot's label,
    /// picture and color inside its Bot Chat — each bot its own, never the
    /// workspace's — and the active workspace profile's identity for
    /// ordinary conversations.
    func testConversationAgentIdentityTracksTheOwningBot() async {
        let atlas = makeBot(
            name: "atlas",
            canonicalID: "stored-atlas",
            botTitle: "Atlas Prime",
            hasAvatar: true,
            appearanceColor: "purple"
        )
        let bo = makeBot(name: "bo", canonicalID: "stored-bo")
        // The roster the refresh answers with, swapped between refreshes to
        // simulate desktop-side renames landing mid-chat.
        var roster: [BotProfile] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-row-\(id)",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: roster, supportsBotProtocol: true)
            },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "stored-\(profile)", resolvedID: "runtime-\(profile)", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        // No conversation open: the workspace's identity, exactly as the
        // transcript always presented it.
        XCTAssertEqual(harness.appState.conversationIdentityProfile, harness.appState.activeProfile)
        XCTAssertEqual(
            harness.appState.conversationAgentIdentity.name,
            harness.appState.profileDisplayName(harness.appState.activeProfile)
        )

        // Opened before any roster refresh: the registry's captured label
        // (noted at the open) names the bot, with no picture or color yet.
        let openedAtlas = await harness.appState.openBotChat(for: atlas)
        XCTAssertTrue(openedAtlas)
        XCTAssertEqual(harness.appState.conversationIdentityProfile, "atlas")
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Atlas Prime")
        XCTAssertNil(harness.appState.conversationAgentIdentity.botFace,
                     "no roster row, no bot face yet")
        XCTAssertNil(harness.appState.conversationAgentIdentity.photoURL,
                     "a Bot Chat never presents the workspace profile's photo")

        // Roster evidence lands: the SAME bot's picture and color join the
        // label — still its own identity, not the workspace's.
        roster = [atlas, bo]
        await harness.appState.refreshBotRoster()
        let atlasPicture = UIImage()
        harness.appState.setBotAvatarImageForTesting(atlasPicture, for: atlas)
        let atlasIdentity = harness.appState.conversationAgentIdentity
        XCTAssertEqual(atlasIdentity.name, "Atlas Prime")
        XCTAssertEqual(atlasIdentity.botFace?.name, "atlas")
        XCTAssertTrue(atlasIdentity.botFace?.image === atlasPicture,
                      "the bot's cached picture faces the chat")
        XCTAssertEqual(atlasIdentity.botFace?.colorString, "purple")

        // The bot's TITLE renamed on the desktop, then a roster refresh: the
        // captured label still names the chat — the same string the nav
        // title pinned, so a refresh never renames the reply headers and
        // not the title — while the renamed row still supplies the face.
        let retitledAtlas = makeBot(
            name: "atlas",
            canonicalID: "stored-atlas",
            botTitle: "Atlas Renamed",
            hasAvatar: true,
            appearanceColor: "purple"
        )
        roster = [retitledAtlas, bo]
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Atlas Prime",
                       "the captured label wins over the roster's current title")
        XCTAssertTrue(harness.appState.conversationAgentIdentity.botFace?.image === atlasPicture)

        // The bot's PROFILE renamed on the desktop (the old name survives in
        // previousNames): the chat still resolves its row, picture and color.
        // The color arrives PADDED to pin the equality key's canonical trim.
        var renamedProfileAtlas = makeBot(
            name: "atlas-2",
            canonicalID: "stored-atlas",
            botTitle: "Atlas Prime",
            hasAvatar: true,
            appearanceColor: "  green  "
        )
        renamedProfileAtlas.previousNames = ["atlas"]
        roster = [renamedProfileAtlas, bo]
        await harness.appState.refreshBotRoster()
        let renamedPicture = UIImage()
        harness.appState.setBotAvatarImageForTesting(renamedPicture, for: renamedProfileAtlas)
        let renamedIdentity = harness.appState.conversationAgentIdentity
        XCTAssertEqual(renamedIdentity.name, "Atlas Prime")
        XCTAssertEqual(renamedIdentity.botFace?.name, "atlas-2")
        XCTAssertTrue(renamedIdentity.botFace?.image === renamedPicture,
                      "a renamed bot keeps its picture through the previousNames match")
        XCTAssertEqual(renamedIdentity.botFace?.colorString, "green")
        XCTAssertEqual(
            harness.appState.profileGlowTint("atlas"),
            BotAvatarView.color(for: "green", name: "atlas-2"),
            "the glow resolves the renamed bot through the same matcher as the face"
        )
        XCTAssertNil(
            harness.appState.profileGlowTint(harness.appState.activeProfile),
            "a workspace profile no bot answers to keeps the gold accent"
        )

        // A second bot's chat presents the SECOND bot — the identity follows
        // the owning bot, never one fixed profile.
        let openedBo = await harness.appState.openBotChat(for: bo)
        XCTAssertTrue(openedBo)
        XCTAssertEqual(harness.appState.conversationIdentityProfile, "bo")
        let boIdentity = harness.appState.conversationAgentIdentity
        XCTAssertEqual(boIdentity.name, "Bo")
        XCTAssertEqual(boIdentity.botFace?.name, "bo")
        XCTAssertNil(boIdentity.botFace?.image)
        // No color in Hermes: its starter face's, the second one (by name,
        // after atlas-2).
        XCTAssertEqual(boIdentity.botFace?.starterFace, 1)
        XCTAssertEqual(boIdentity.botFace?.colorString, StarterFaces.set[1].hex)
    }

    /// A resume that rotates the Bot Chat's runtime id carries the captured
    /// label onto the rotated id: the reply headers keep presenting the
    /// label the nav title pinned instead of falling to the roster's
    /// current one.
    func testRotatedBotChatResumeCarriesCapturedLabel() async {
        let bo = makeBot(name: "bo", canonicalID: "stored-bo")
        // The roster already carries a RETITLED row: if the captured label
        // were stranded on the pre-rotation id, this label would take over.
        let retitledBo = makeBot(name: "bo", canonicalID: "stored-bo", botTitle: "Bo II")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id == "runtime-bo" ? "runtime-bo-rot" : id,
                    storedSessionId: "stored-bo",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [retitledBo], supportsBotProtocol: true)
            },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "stored-\(profile)", resolvedID: "runtime-\(profile)", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botRoster.map(\.name), ["bo"],
                       "the retitled roster row this test's premise depends on committed")

        let opened = await harness.appState.openBotChat(for: bo)
        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-bo-rot",
                       "the resume stub rotated the runtime id and the open adopted it")
        XCTAssertEqual(
            harness.appState.conversationAgentIdentity.name, "Bo",
            "the captured label travels to the rotated id; the roster's retitled label must not take over"
        )
        XCTAssertEqual(harness.appState.activeSessionTitle, "Bo")
    }

    /// The main bot's open Bot Chat goes by its Conduit name, and a rename
    /// on the Profiles card renames it there too (#1457).
    func testTheMainBotsOpenBotChatFollowsItsConduitName() async {
        let main = makeBot(name: "default", canonicalID: "stored-default")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-default",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in BotRosterSnapshot(bots: [main], supportsBotProtocol: true) },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "stored-\(profile)", resolvedID: "runtime-\(profile)", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        let opened = await harness.appState.openBotChat(for: harness.appState.botRoster.first ?? main)
        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.activeSessionTitle, "Hermes")
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Hermes")

        let failure = await harness.appState.renameProfile("default", to: "Jarvis")
        XCTAssertNil(failure)
        XCTAssertEqual(harness.appState.activeSessionTitle, "Jarvis")
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Jarvis", "the reply headers too")
    }

    func testMissingCanonicalCreatesHiddenTitledChatThenOpensStoredID() async {
        var order: [String] = []
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                order.append("open:\(profile ?? "nil")")
                resumedIDs.append(id)
                // Hermes resumes a chat by its stored key and answers 4007
                // for a runtime id (`uuid4().hex[:8]`), even a live one.
                guard id == "stored-new" else {
                    throw RpcError(code: 4007, message: "session not found")
                }
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    storedSessionId: "stored-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                order.append("lookup")
                return []
            },
            createBotChat: { _, profile in
                order.append("create:\(profile)")
                return ("runtime-new", "stored-new")
            },
            titleBotChat: { _, sessionID, title, profile in
                order.append("title:\(sessionID):\(title):\(profile)")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(
            order.first, "lookup",
            "the registry lookup always precedes creation"
        )
        XCTAssertTrue(order.contains("create:atlas"))
        XCTAssertTrue(
            order.contains("title:runtime-new:\(BotMode.canonicalChatTitle):atlas"),
            "the eager title names the bot profile it addresses"
        )
        XCTAssertTrue(
            (order.firstIndex { $0.hasPrefix("open:") } ?? order.endIndex) > (order.firstIndex { $0.hasPrefix("title:") } ?? 0),
            "the open only happens after the canonical title landed"
        )
        XCTAssertEqual(order.last, "open:atlas", "the open resumes under the BOT's profile scope")
        XCTAssertEqual(resumedIDs, ["stored-new"], "a new Bot Chat opens by its stored id, as Desktop's does")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testCreateWithoutStoredIDOpensTheTitledRowTheLookupFinds() async {
        var lookups = 0
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                guard id == "stored-new" else {
                    throw RpcError(code: 4007, message: "session not found")
                }
                return SessionResumeResult(
                    sessionId: "runtime-new",
                    storedSessionId: "stored-new",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                lookups += 1
                return lookups == 1
                    ? []
                    : [BotChatLookupRow(id: "stored-new", title: "Bot Chat")]
            },
            createBotChat: { _, _ in ("runtime-new", nil) },
            titleBotChat: { _, _, _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(lookups, 2, "a create with no stored id finds its titled row by name")
        XCTAssertEqual(resumedIDs, ["stored-new"], "the runtime id is never resumed")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-new")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testCreationTitleCollisionAdoptsWinnerInsteadOfForking() async {
        var createCalls = 0
        var lookups = 0
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, id, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-winner",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                lookups += 1
                // First consultation: confirmed absence. Second (post-collision
                // adoption re-lookup): another writer holds the canonical row.
                return lookups == 1
                    ? []
                    : [BotChatLookupRow(id: "stored-winner", resolvedID: "runtime-winner", title: "Bot Chat")]
            },
            createBotChat: { _, _ in
                createCalls += 1
                return ("runtime-stray", nil)
            },
            titleBotChat: { _, _, _, _ in
                throw RpcError(code: 4022, message: "Title 'Bot Chat' is already in use by session stored-winner")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(createCalls, 1, "the stray lazy session is created once and then abandoned")
        XCTAssertEqual(lookups, 2, "the collision re-consults the registry")
        XCTAssertEqual(resumedIDs, ["runtime-winner"], "the winner's lineage tip is opened, never our stray")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-winner")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testTitleFailureOtherThanCollisionFailsClosedWithoutOpening() async {
        var openCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, _, _ in
                openCalls += 1
                return SessionResumeResult(
                    sessionId: "runtime-stray",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in [] },
            createBotChat: { _, _ in ("runtime-stray", nil) },
            titleBotChat: { _, _, _, _ in
                throw RpcError(code: 5000, message: "state.db is locked")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertFalse(opened)
        XCTAssertEqual(openCalls, 0, "an untitled lazy row must never be opened: the registry has no entry yet")
        XCTAssertNotNil(harness.appState.errorMessage)
    }

    /// A bot open records the conversation the user is now viewing — with its
    /// KIND. The reference is what a relaunch restores from, so recording it as
    /// an ordinary conversation of the dashboard profile (the pre-type
    /// behavior) would reopen a bot's forever chat from the Sessions surface;
    /// recording nothing would lose the conversation the user was in. The
    /// workspace's ORDINARY selection is protected by the reference's kind, not
    /// by refusing to remember it.
    func testBotOpenRecordsTypedReferenceWithoutClaimingTheOrdinarySurface() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, id, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        _ = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        let stored = harness.store.lastSession(for: "default")
        XCTAssertEqual(stored?.kind, SessionReference.Kind.bot, "the Bot Chat is remembered as a Bot Chat")
        XCTAssertEqual(stored?.scopeProfile, "atlas")
        XCTAssertNil(
            harness.appState.sessions.first(where: { $0.id == "stored-1" }),
            "the Sessions surface still carries no bot row"
        )
        let persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertFalse(
            persisted?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "the bot chat never writes the workspace's ordinary title cache: \(persisted ?? [:])"
        )
    }

    func testConcurrentBotOpensShareOneFlight() async {
        var lookupCalls = 0
        var resumeCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSession: { _, id, _ in
                resumeCalls += 1
                try? await Task.sleep(nanoseconds: 20_000_000)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                lookupCalls += 1
                return [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        async let first: Bool = harness.appState.openBotChat(for: bot)
        async let second: Bool = harness.appState.openBotChat(for: bot)
        let (firstResult, secondResult) = await (first, second)

        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(lookupCalls, 1, "double-tapping a row must not consult the registry twice")
        XCTAssertEqual(resumeCalls, 1)
    }

    func testRosterRefreshDropsStaleResponseAfterServerIdentityChange() async {
        // The seam captures the state by box so the response can race the
        // outgoing server's teardown: by the time it lands,
        // prepareChatResumeForConnection has already bumped the epoch.
        var capturedState: AppState?
        let staleBot = makeBot(name: "stale-bot")
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(
                    "https://one.example",
                    forKey: "conduit.chatResumeServerIdentity.v1"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                botRoster: { _ in
                    _ = capturedState?.prepareChatResumeForConnection(
                        to: "https://elsewhere.example",
                        dashboardID: UUID()
                    )
                    return BotRosterSnapshot(bots: [staleBot], supportsBotProtocol: true)
                }
            )
        )
        capturedState = harness.appState
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        await harness.appState.refreshBotRoster()

        XCTAssertEqual(
            harness.appState.botRoster.map(\.name), [],
            "a roster answer captured under an older epoch must never describe the new server"
        )
        XCTAssertEqual(harness.appState.botModePhase, .idle)
    }

    func testResolverPinsRosterCanonicalAmongLegacyForks() throws {
        let rows = [
            BotChatLookupRow(id: "stray-1", title: "Bot Chat"),
            BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")
        ]

        let resolution = BotChatResolver.resolve(rows: rows, rosterCanonicalID: "stored-1")

        XCTAssertEqual(
            try resolution.get(),
            .openExisting(registryID: "stored-1", resumeID: "runtime-1"),
            "the roster's server-resolved registry breaks ties among legacy forks"
        )
    }

    func testResolverFallsBackToFirstCanonicalWhenRosterPinMisses() throws {
        let rows = [
            BotChatLookupRow(id: "a-1", title: "Bot Chat"),
            BotChatLookupRow(id: "b-1", title: "Bot Chat")
        ]

        let resolution = BotChatResolver.resolve(rows: rows, rosterCanonicalID: "not-present")

        XCTAssertEqual(
            try resolution.get(),
            .openExisting(registryID: "a-1", resumeID: "a-1"),
            "a pin that matches none of the forks falls back to the listing order"
        )
    }

    // MARK: - PR #170 review triage regressions

    func testLookupDecoderRejectsAnyMalformedRowInsteadOfDiscarding() {
        // A conforming gateway always emits non-empty ids, but the decoder
        // is the identity registry: one malformed row makes the WHOLE
        // lookup unreliable, and an unreliable lookup must read as failure —
        // never as confirmed absence (which is what authorizes minting).
        let payload: [String: AnyCodable] = [
            "sessions": .array([
                .object([
                    "id": .string("stored-1"),
                    "title": .string("Bot Chat")
                ]),
                // Structurally malformed: no id at all.
                .object([
                    "title": .string("Bot Chat")
                ])
            ])
        ]

        XCTAssertNil(
            BotChatLookupDecoder.decode(.object(payload)),
            "a malformed row must fail the whole lookup, never shrink it"
        )
    }

    func testLookupDecoderRejectsNonDictionaryRow() {
        let payload: [String: AnyCodable] = [
            "sessions": .array([
                .string("not-a-row")
            ])
        ]

        XCTAssertNil(BotChatLookupDecoder.decode(.object(payload)))
    }

    func testSupersededRosterRefreshDoesNotClearNewerRefreshClaim() async {
        // Boxes the two seam invocations can poll from the test body.
        final class Gate: @unchecked Sendable {
            var open = false
            var calls = 0
        }
        let releaseFirst = Gate()
        // Bounded wait on the seam's call count: a fixed sleep races a slow
        // runner, and a first refresh that starts only AFTER the server
        // switch belongs to the new identity (the second then joins it).
        func waitForRosterCall(_ count: Int) async {
            for _ in 0..<500 where releaseFirst.calls < count {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(releaseFirst.calls, count, "roster call \(count) never started")
        }
        let rosterBot = makeBot(name: "atlas")
        let staleBot = makeBot(name: "stale-bot")
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(
                    "https://one.example",
                    forKey: "conduit.chatResumeServerIdentity.v1"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                botRoster: { _ in
                    releaseFirst.calls += 1
                    if releaseFirst.calls == 1 {
                        while !releaseFirst.open {
                            try? await Task.sleep(nanoseconds: 10_000_000)
                        }
                        return BotRosterSnapshot(bots: [staleBot], supportsBotProtocol: true)
                    }
                    // The newer refresh holds the claim long enough for the
                    // superseded one to finish and (wrongly) release it.
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    return BotRosterSnapshot(bots: [rosterBot], supportsBotProtocol: true)
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let first = Task { @MainActor [weak harnessState = harness.appState] in
            await harnessState?.refreshBotRoster()
        }
        await waitForRosterCall(1)
        // Server switch: bumps the epoch and resets the single-flight flag.
        _ = harness.appState.prepareChatResumeForConnection(
            to: "https://elsewhere.example",
            dashboardID: UUID()
        )
        let second = Task { @MainActor [weak harnessState = harness.appState] in
            await harnessState?.refreshBotRoster()
        }
        await waitForRosterCall(2)
        XCTAssertTrue(
            harness.appState.isRefreshingBotRoster,
            "the newer refresh owns the single-flight claim"
        )

        releaseFirst.open = true
        await first.value
        XCTAssertTrue(
            harness.appState.isRefreshingBotRoster,
            "the superseded refresh completing must NOT clear the newer refresh's claim"
        )
        await second.value
        XCTAssertFalse(harness.appState.isRefreshingBotRoster)
        XCTAssertEqual(harness.appState.botRoster.map(\.name), ["atlas"])
    }

    /// Waits for what the test needs to have happened, never for a time a
    /// slow runner can use up first; false, and a failure, when it doesn't.
    private func reached(
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(what)", file: file, line: line)
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func testSupersededSameSessionBotOpenStaysSilent() async {
        await supersedeSameSessionBotOpen()
    }

    /// The slow runner's order (#5497): the bot's open takes longer to
    /// reach its resume than the 60 ms this once waited.
    func testSupersededSameSessionBotOpenStaysSilentWhenTheBotOpenIsSlow() async {
        await supersedeSameSessionBotOpen(lookupTakes: .milliseconds(400))
    }

    private func supersedeSameSessionBotOpen(
        lookupTakes: Duration = .zero,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // While the bot open is mid-resume, a newer ordinary open of the
        // SAME session id takes over the viewport. The superseded bot open
        // completes afterwards and must stay silent: supersession is
        // navigation state, not an error.
        final class Gate: @unchecked Sendable {
            var open = false
        }
        let releaseBotResume = Gate()
        var resumeCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                resumeCalls += 1
                if resumeCalls == 1 {
                    while !releaseBotResume.open {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                if lookupTakes > .zero { try? await Task.sleep(for: lookupTakes) }
                return [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        let botOpen = Task { @MainActor [weak harnessState = harness.appState] in
            await harnessState?.openBotChat(for: bot)
        }
        // Held in its resume first: the open below would otherwise take the
        // held call itself and never return to release it.
        guard await reached("the bot's open to reach its resume", file: file, line: line, { resumeCalls == 1 }) else {
            releaseBotResume.open = true
            _ = await botOpen.value
            return
        }
        // A newer navigation re-opens the SAME session id through the
        // ordinary path; it takes over the viewport transition.
        _ = await harness.appState.openSession("runtime-1")
        releaseBotResume.open = true

        let opened = (await botOpen.value) ?? false

        XCTAssertEqual(resumeCalls, 2, file: file, line: line)
        XCTAssertFalse(
            opened,
            "the superseded open did not complete — the newer navigation owns the viewport",
            file: file, line: line
        )
        XCTAssertNil(
            harness.appState.errorMessage,
            "a superseded bot open is navigation state, never an error",
            file: file, line: line
        )
    }

    // MARK: - review-hardening regressions

    func testStrayCatalogRowDoesNotBlockCanonicalOpen() async {
        // A visible stray row for the canonical chat (older server data) sits
        // in the raw catalog under the BOT's profile. The ordinary workspace
        // guard protects dashboard opens; a bot open carries its own profile
        // and must proceed through the ordinary machinery anyway.
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                _ = profile
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [
            makeSessionSummary(id: "runtime-1", title: "Bot Chat", storedID: "stored-1", profile: "atlas")
        ]

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened, "a stray cross-profile catalog row must not block the canonical open")
        XCTAssertEqual(resumedIDs, ["runtime-1"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testCreateCollisionAdoptsWinnerInsteadOfForking() async {
        var createCalls = 0
        var lookups = 0
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-winner",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                lookups += 1
                return lookups == 1
                    ? []
                    : [BotChatLookupRow(id: "stored-winner", resolvedID: "runtime-winner", title: "Bot Chat")]
            },
            // Some gateways enforce the canonical name at create time.
            createBotChat: { _, _ in
                createCalls += 1
                throw RpcError(code: 4022, message: "Title 'Bot Chat' is already in use by session stored-winner")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(createCalls, 1)
        XCTAssertEqual(lookups, 2, "a create-time collision re-consults the registry")
        XCTAssertEqual(resumedIDs, ["runtime-winner"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-winner")
        XCTAssertNil(harness.appState.errorMessage)
    }

    func testRefreshFailureWithEstablishedRosterSurfacesNotice() async {
        var calls = 0
        let rosterBot = makeBot(name: "atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                calls += 1
                if calls == 1 {
                    return BotRosterSnapshot(bots: [rosterBot], supportsBotProtocol: true)
                }
                throw RpcError(code: 5000, message: "gateway restart in progress")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)

        await harness.appState.refreshBotRoster()

        guard case .failed(let message) = harness.appState.botModePhase else {
            return XCTFail("a failed refresh over an established roster must surface the notice phase")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(
            harness.appState.botRoster.map(\.name), ["atlas"],
            "the stale roster stays visible under the failure notice"
        )
    }

    func testServerSwitchCancelsInFlightBotOpen() async {
        // The switch lands while the flight is held in its resume, not after
        // a fixed 60 ms: on a loaded runner the open finished navigating
        // instead of being abandoned (hosted Smoke on Xcode 27, 2026-11-13,
        // #2326). The resume waits for the test to release it.
        let (resumingStream, resumingSignal) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseResume) = AsyncStream<Void>.makeStream()
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(
                    "https://one.example",
                    forKey: "conduit.chatResumeServerIdentity.v1"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, id, _, _ in
                    // The flight is mid-resume when the server switches.
                    resumingSignal.yield()
                    for await _ in releaseStream { break }
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        async let opened: Bool = harness.appState.openBotChat(for: bot)
        // Bounded: an open that never reaches its resume fails here instead
        // of hanging the run.
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            resumingSignal.finish()
        }
        var resuming = resumingStream.makeAsyncIterator()
        let reachedResume = await resuming.next() != nil
        watchdog.cancel()
        guard reachedResume else {
            releaseResume.finish()
            XCTFail("the open must reach its resume before the server switch")
            _ = await opened
            return
        }
        _ = harness.appState.prepareChatResumeForConnection(
            to: "https://elsewhere.example",
            dashboardID: UUID()
        )
        releaseResume.finish()
        let result = await opened

        XCTAssertFalse(result, "a server switch must abandon the in-flight bot open")
        XCTAssertNil(
            harness.appState.errorMessage,
            "an abandoned flight stays silent: the refusal text describes the outgoing server"
        )
        XCTAssertEqual(
            harness.appState.activeSessionId, nil,
            "the stale flight must not navigate the UI against the outgoing server"
        )
        XCTAssertTrue(harness.appState.botRoster.isEmpty)
        XCTAssertEqual(harness.appState.botModePhase, BotModePhase.idle)
    }

    /// Issue 2085: an open from a list of bots that a server switch
    /// cancelled is superseded, not failed. The next server's list says
    /// nothing about the outgoing server's bot, and the list's marks go with
    /// the rest of Bot Mode's state.
    func testServerSwitchCancelledListOpenSaysNothingOnTheNextServer() async {
        var lookupIsOut = false, releaseLookup = false
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set("https://one.example", forKey: "conduit.chatResumeServerIdentity.v1")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(sessionId: id, storedSessionId: "stored-1", messages: [],
                                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
                },
                refreshContext: { _, _ in },
                findBotChat: { _, _ in
                    // The lookup is out when the server switches, and
                    // comes back only after it.
                    lookupIsOut = true
                    while !releaseLookup { try await Task.sleep(nanoseconds: 10_000_000) }
                    return [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        let appState = harness.appState
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")
        appState.showSidebar = true
        appState.beginOpeningBotChat(bot.name)
        async let opened: Bool = appState.openBotChatFromList(bot)
        guard await reached("the bot's lookup to be out", { lookupIsOut }) else {
            releaseLookup = true
            _ = await opened
            return
        }
        _ = appState.prepareChatResumeForConnection(to: "https://elsewhere.example", dashboardID: UUID())
        XCTAssertNil(appState.botChatComingOverAnother, "the cover went with the outgoing server's open")
        XCTAssertFalse(appState.botChatCoversOpenChat, "the list's marks went with it too")
        XCTAssertFalse(appState.placesConversationAsBotChat)
        let sidebarAfterSwitch = appState.showSidebar
        releaseLookup = true
        let result = await opened

        XCTAssertFalse(result)
        XCTAssertNil(appState.botsListNotice, "the next server's list says nothing about the outgoing server's bot")
        XCTAssertNil(appState.errorMessage)
        XCTAssertEqual(appState.showSidebar, sidebarAfterSwitch, "the next server's screen is left as the switch laid it out")
    }

    func testBackfillWindowCarriesBotProfileScope() async {
        var hydrationProfiles: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            persistedTranscript: { sessionId, profile, _ in
                hydrationProfiles.append(profile)
                // A full tail-anchored page (echoed order=latest, limit ==
                // rawReturned) so the window stamp runs and the backfill
                // affordance arms.
                var rows: [[String: Any]] = []
                for index in 0..<PersistedTranscriptPagination.pageSize {
                    rows.append([
                        "id": "row-\(index)",
                        "role": "user",
                        "content": "row \(index)",
                        "timestamp": String(index)
                    ])
                }
                return .payload([
                    "session_id": sessionId,
                    "messages": rows,
                    "pagination": [
                        "limit": PersistedTranscriptPagination.pageSize,
                        "offset": 0,
                        "order": "latest",
                        "returned": PersistedTranscriptPagination.pageSize
                    ]
                ])
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(hydrationProfiles, ["atlas"], "the persisted-history hydration addresses the bot profile")
        XCTAssertEqual(
            harness.appState.persistedTranscriptWindow?.profile, "atlas",
            "the backfill window is stamped with the bot scope so older pages fetch from the bot's store"
        )
        XCTAssertTrue(
            harness.appState.canLoadEarlierMessagesForActiveConversation,
            "the ownership gate must accept the bot-scoped window while the chat is active"
        )
    }

    func testCreateStageGenericFailureFailsClosedWithoutOpening() async {
        var openCalls = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                openCalls += 1
                return SessionResumeResult(
                    sessionId: "runtime-stray",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in [] },
            createBotChat: { _, _ in
                throw RpcError(code: 5000, message: "profile backend unavailable")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertFalse(opened)
        XCTAssertEqual(openCalls, 0, "a failed create never opens the lazy runtime")
        XCTAssertNotNil(harness.appState.errorMessage)
        XCTAssertEqual(harness.appState.botModePhase, BotModePhase.idle)
    }

    // MARK: - bot title-cache regressions

    /// Opens a canonical Bot Chat as the ACTIVE session and then refreshes
    /// the catalog, whose raw row is titled exactly "Bot Chat". Neither the
    /// visible label nor the PERSISTED ordinary active-title cache may pick
    /// the wire title up (the cold-restore bug).
    func testCatalogRefreshNeverPersistsBotChatTitleForActiveBotConversation() async {
        let harness = makeBotHarness(
            sessionCatalogLoader: { _ in
                [self.makeSessionSummary(
                    id: "runtime-1",
                    title: BotMode.canonicalChatTitle,
                    storedID: "stored-1",
                    profile: "default"
                )]
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, id, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        let opened = await harness.appState.openBotChat(for: bot)

        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, bot.displayLabel)

        await harness.appState.loadSessions()

        XCTAssertEqual(
            harness.appState.activeSessionTitle, bot.displayLabel,
            "the catalog's literal Bot Chat row must not displace the bot's display label"
        )
        let persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertFalse(
            persisted?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "the wire title must never enter the persisted ordinary title cache: \(persisted ?? [:])"
        )
    }

    /// A .sessionTitle event addressed to the canonical Bot Chat may update
    /// catalog rows, but must never overwrite the active bot label or
    /// persist the literal wire title into the ordinary cache.
    func testSessionTitleEventNeverPersistsBotChatTitleForActiveBotConversation() async {
        let harness = makeBotHarness(
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSession: { _, id, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")
        let opened = await harness.appState.openBotChat(for: bot)
        XCTAssertTrue(opened)
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")

        harness.appState.handleStreamEvent(
            .sessionTitle(runtimeSessionId: "runtime-1", storedSessionId: "stored-1", title: BotMode.canonicalChatTitle)
        )

        XCTAssertEqual(
            harness.appState.activeSessionTitle, bot.displayLabel,
            "the event must not overwrite the bot's display label"
        )
        let persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertFalse(
            persisted?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "the event title must never enter the persisted ordinary title cache: \(persisted ?? [:])"
        )
    }

    /// Ordinary (non-bot) sessions keep both title paths exactly as before.
    func testOrdinaryActiveSessionTitlesStillPersistThroughBothPaths() async {
        let harness = makeBotHarness(
            sessionCatalogLoader: { _ in
                [self.makeSessionSummary(id: "ordinary-1", title: "Fresh Catalog Title")]
            },
            lifecycleOperations: ChatResumeLifecycleOperations()
        )

        harness.appState.activeSessionId = "ordinary-1"
        await harness.appState.loadSessions()

        XCTAssertEqual(harness.appState.activeSessionTitle, "Fresh Catalog Title")
        var persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertEqual(persisted?["default"], "Fresh Catalog Title")

        harness.appState.handleStreamEvent(
            .sessionTitle(runtimeSessionId: "ordinary-1", storedSessionId: "stored-ordinary", title: "Event Title")
        )
        XCTAssertEqual(harness.appState.activeSessionTitle, "Event Title")
        persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertEqual(persisted?["default"], "Event Title")
    }

    /// The `.task(id:)` identity change cancels the VIEW task while its
    /// refresh is in flight. A replacement that only bails on the
    /// single-flight guard strands `.loading`: the cancelled holder releases
    /// the claim without committing a phase. The refresh now runs
    /// unstructured and late callers JOIN it, so the cancel can no longer
    /// kill the work and the roster still commits.
    func testRosterRefreshJoinKeepsPhaseAliveWhenCallerTaskIsCancelled() async {
        final class Gate: @unchecked Sendable {
            var open = false
        }
        let releaseFirst = Gate()
        var stubCalls = 0
        let rosterBot = makeBot(name: "atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                stubCalls += 1
                if stubCalls == 1 {
                    // This await is the network boundary where a cancelled
                    // VIEW task used to kill the in-flight refresh.
                    try Task.checkCancellation()
                    while !releaseFirst.open {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                    return BotRosterSnapshot(bots: [rosterBot], supportsBotProtocol: true)
                }
                return BotRosterSnapshot(bots: [], supportsBotProtocol: true)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let first = Task { @MainActor [weak harnessState = harness.appState] in
            await harnessState?.refreshBotRoster()
        }
        _ = await reached("the first roster read to be out") { stubCalls == 1 }
        // Set in the same main-actor turn that joins the read, so once it's
        // seen here the second refresh is waiting on the first one's.
        var secondJoined = false
        let second = Task { @MainActor [weak harnessState = harness.appState] in
            secondJoined = true
            await harnessState?.refreshBotRoster()
        }
        _ = await reached("the second refresh to join it") { secondJoined }
        first.cancel()
        releaseFirst.open = true
        await second.value
        await first.value
        XCTAssertEqual(stubCalls, 1, "the second refresh joined the first one's read")

        XCTAssertEqual(
            harness.appState.botModePhase, .available,
            "a cancelled view task must not strand the roster on .loading"
        )
        XCTAssertEqual(harness.appState.botRoster.map(\.name), ["atlas"])
    }

    // MARK: - PR #170 triage: reserved-row resume boundary

    /// Cold launch has neither a roster nor a bot-chat registry entry, so the
    /// reserved exact title is the only signal that can keep a stale/legacy
    /// visible canonical row out of the ordinary automatic resume selection.
    /// The row must not become this workspace's active conversation (which is
    /// what seeds the cold-restore selection and persists the wire title),
    /// while the published catalog itself stays untouched.
    func testAutomaticResumeNeverSelectsReservedBotChatRow() async {
        let botChatRow = makeSessionSummary(
            id: "runtime-bot",
            title: BotMode.canonicalChatTitle,
            storedID: "stored-bot"
        )
        let ordinaryRow = makeSessionSummary(id: "ordinary-1", title: "Design review")
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [botChatRow, ordinaryRow] },
            openSession: { _, id, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        XCTAssertTrue(harness.appState.botRoster.isEmpty, "a cold launch carries no roster")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            Set(resumedIDs),
            Set(["ordinary-1"]),
            "the reserved canonical row is never a resume candidate"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-1")
        XCTAssertEqual(
            harness.store.lastSessionID(for: "default"),
            "ordinary-1",
            "the cold-restore selection belongs to the ordinary conversation, not the bot chat"
        )
        let persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertEqual(persisted?["default"], "Design review")
        XCTAssertFalse(
            persisted?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "the reserved wire title must never enter the persisted ordinary title cache: \(persisted ?? [:])"
        )
        XCTAssertTrue(
            harness.appState.sessions.contains { $0.title == BotMode.canonicalChatTitle },
            "the filter is selection-only: the published catalog keeps the row"
        )
    }

    /// The reserved row is not a fallback either. When it is the only
    /// candidate, ordinary selection declines (the pre-existing "no eligible
    /// chat" behaviour) rather than adopting a bot's forever chat as this
    /// workspace's conversation. The resume seam is what makes the assertion
    /// meaningful: it proves the row was never even attempted, not that a
    /// failed resume happened to leave the state clean.
    func testAutomaticResumeDeclinesWhenOnlyCandidateIsReservedBotChat() async {
        let botChatRow = makeSessionSummary(
            id: "runtime-bot",
            title: BotMode.canonicalChatTitle,
            storedID: "stored-bot"
        )
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [botChatRow] },
            openSession: { _, id, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertTrue(resumedIDs.isEmpty, "the reserved row is never resumed: \(resumedIDs)")
        XCTAssertNil(harness.appState.activeSessionId, "the reserved row is never adopted")
        XCTAssertNil(harness.store.lastSessionID(for: "default"))
        let persisted = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertFalse(
            persisted?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "declining must not persist the reserved title either: \(persisted ?? [:])"
        )
    }

    /// A canonical Bot Chat known to the registry can still be opened through
    /// the ORDINARY path (`requestOpenSession` and friends pass no
    /// conversation profile). Ownership must therefore come from registry
    /// identity, so the raw catalog row titled "Bot Chat" never reaches the
    /// persisted ordinary title cache — while ordinary opens are unchanged.
    func testOrdinaryOpenOfRegistryKnownBotChatNeverPersistsWireTitle() async {
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                resumedProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id == "runtime-1" ? "stored-1" : nil,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let bot = makeBot(name: "atlas")

        // The roster's own open registers the canonical conversation.
        let openedAsBot = await harness.appState.openBotChat(for: bot)
        XCTAssertTrue(openedAsBot)
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, bot.displayLabel)
        XCTAssertEqual(resumedProfiles, ["atlas"])

        // A stale/legacy visible canonical row sits in the raw catalog.
        harness.appState.sessions = [
            makeSessionSummary(
                id: "runtime-1",
                title: BotMode.canonicalChatTitle,
                storedID: "stored-1"
            )
        ]

        let reopenedOrdinary = await harness.appState.openSession("runtime-1")
        XCTAssertTrue(reopenedOrdinary, "a registry-known bot chat still opens through the ordinary path")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.kind,
            SessionReference.Kind.bot,
            "the conversation is remembered with its KIND, whatever path opened it"
        )
        XCTAssertEqual(
            harness.appState.activeSessionTitle,
            bot.displayLabel,
            "the reserved wire title never displaces the bot's display label"
        )
        let persistedAfterOrdinaryOpen = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertFalse(
            persistedAfterOrdinaryOpen?.values.contains(BotMode.canonicalChatTitle) ?? false,
            "ordinary opens of a bot conversation never persist the wire title: \(persistedAfterOrdinaryOpen ?? [:])"
        )

        // An ordinary conversation keeps persisting its title exactly as before.
        harness.appState.sessions = [
            makeSessionSummary(
                id: "runtime-1",
                title: BotMode.canonicalChatTitle,
                storedID: "stored-1"
            ),
            makeSessionSummary(id: "ordinary-1", title: "Design review")
        ]
        let openedOrdinary = await harness.appState.openSession("ordinary-1")
        XCTAssertTrue(openedOrdinary)
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-1")
        let persistedAfterOrdinarySession = lastHarnessDefaults?.dictionary(
            forKey: "conduit.activeSessionTitlesByProfile.v1"
        ) as? [String: String]
        XCTAssertEqual(persistedAfterOrdinarySession?["default"], "Design review")
    }

    /// A canonical Bot Chat's identity IS the exact title "Bot Chat", so it
    /// must never enter automatic title generation — a generated rename would
    /// break the exact-title lookup that resolves the profile's forever chat.
    /// Ordinary conversations keep the historical recovery scheduling.
    func testSecondaryTitleRecoveryNeverSchedulesForCanonicalBotChat() async {
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                // The recovery's own historical gate: it only runs for a
                // non-default workspace profile.
                defaults.set("analyst", forKey: "conduit.activeProfile")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, id, _, profile in
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id == "runtime-1" ? "stored-1" : nil,
                        messages: [
                            ChatMessage(id: "user-1", role: .user, content: "Question", timestamp: "1"),
                            ChatMessage(id: "assistant-1", role: .assistant, content: "Answer", timestamp: "2")
                        ],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "analyst"
        )
        XCTAssertEqual(harness.appState.activeProfile, "analyst")

        let openedAsBot = await harness.appState.openBotChat(for: makeBot(name: "atlas"))
        XCTAssertTrue(openedAsBot)
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(resumedProfiles, ["atlas"])
        XCTAssertFalse(
            harness.appState.hasSecondaryTitleRecoveryScheduled(forSessionID: "runtime-1"),
            "a canonical Bot Chat never enters automatic title recovery"
        )

        // Positive control: the same entry point still schedules for an
        // ordinary conversation, so the assertion above cannot be vacuous.
        harness.appState.sessions = [
            makeSessionSummary(id: "ordinary-1", title: "Design review", profile: "analyst")
        ]
        let openedOrdinary = await harness.appState.openSession("ordinary-1")
        XCTAssertTrue(openedOrdinary)
        XCTAssertTrue(
            harness.appState.hasSecondaryTitleRecoveryScheduled(forSessionID: "ordinary-1"),
            "ordinary conversations keep the historical title-recovery scheduling"
        )
    }

    // MARK: - session kind across restoration

    /// A bot chat's open CAN legitimately rotate the runtime id (a documented
    /// `session.resume` behavior). Recording the conversation's KIND must
    /// therefore not depend on the resumed runtime id being the id the open
    /// requested: the stored reference must name a Bot Chat however the resume
    /// answered, so a relaunch restores it against the bot's profile instead of
    /// treating it as an ordinary conversation of the workspace that happened
    /// to be active.
    func testBotOpenRecordsTypedReferenceThroughRotatedRuntime() async {
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                resumedProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: "runtime-rotated",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))

        XCTAssertTrue(opened)
        XCTAssertEqual(resumedProfiles, ["atlas"], "the bot chat resumes its own profile")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-rotated")
        let stored = harness.store.lastSession(for: "default")
        XCTAssertEqual(
            stored?.kind,
            SessionReference.Kind.bot,
            "the rotated runtime is still the known Bot Chat"
        )
        XCTAssertEqual(stored?.scopeProfile, "atlas")
        XCTAssertEqual(
            stored?.resumeProfileScope,
            "atlas",
            "a restored Bot Chat addresses the BOT's store, never the workspace's"
        )
        XCTAssertEqual(
            harness.appState.botConversationProfileForTesting("runtime-rotated"),
            "atlas",
            "every identity of the adopted conversation resolves to its bot profile"
        )
    }

    /// The bot tapped last opens, even when an earlier tap's lookup comes
    /// back after its own: each tap begins its navigation before the
    /// lookup, so the earlier open stands down. Meanwhile the screen names
    /// the coming bot over the chat open before (Eric 2026-11-09: a bot
    /// opened from Bots Home was sometimes the wrong one).
    func testTheBotTappedLastOpensWhicheverLookupLandsLast() async {
        let atlasLookup = ControlledSuspension()
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                resumedProfiles.append(profile)
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                if profile == "atlas" { await atlasLookup.suspend() }
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")
        let scout = makeBot(name: "scout")

        let atlasOpen = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatOutcome(for: atlas)
        }
        await atlasLookup.waitUntilSuspended()
        XCTAssertEqual(harness.appState.botChatComingOverAnother, "Atlas",
                       "the screen names the tapped bot, not the chat open before")

        let scoutOpened = await harness.appState.openBotChat(for: scout)
        atlasLookup.resume()
        let atlasOutcome = await atlasOpen.value

        XCTAssertTrue(scoutOpened)
        XCTAssertEqual(atlasOutcome, .superseded, "the earlier tap's late lookup opens nothing")
        XCTAssertEqual(resumedProfiles, ["scout"])
        XCTAssertEqual(harness.appState.activeBotChatProfile, "scout")
        XCTAssertNil(harness.appState.botChatOnItsWay)
        XCTAssertNil(harness.appState.botChatComingOverAnother)
        XCTAssertNil(harness.appState.errorMessage, "a superseded open is no failure")
    }

    /// A list's tap covers the chat open before from the tap itself: the
    /// shell pushes the screen before the open's task begins its
    /// navigation, and the pushed screen showed the chat open before for its
    /// first frames (cold start: the default Bot Chat flashed before the
    /// cover). The open's end, a newer navigation and a room's mark take it.
    /// The mark puts up the cover alone: the rest of the screen (title,
    /// composer, toolbar, panels) waits for the open's own navigation, so
    /// the screen pushed with the tap is built as before (a first tap after
    /// a cold launch popped back; Debug overflowed the stack in the push).
    func testAListsTapCoversTheChatOpenBeforeFromTheTap() {
        let appState = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations()).appState

        appState.beginOpeningBotChat("atlas", label: "Atlas")
        XCTAssertEqual(appState.botChatCoverBot, "atlas", "covered before the open's task runs")
        XCTAssertEqual(appState.botChatComing?.bot, "atlas")
        XCTAssertNil(appState.botChatComingOverAnother, "the mark leaves the pushed screen's controls as they were")
        XCTAssertTrue(appState.botChatCoversOpenChat)
        appState.endOpeningBotChat("atlas")
        XCTAssertNil(appState.botChatCoverBot, "the open's end takes the cover")

        appState.beginOpeningBotChat("atlas", label: "Atlas")
        appState.beginExplicitChatViewportTransition()
        XCTAssertNil(appState.botChatCoverBot, "a newer navigation takes the cover")
        appState.endOpeningBotChat("atlas")

        appState.beginOpeningBotChat("atlas", label: "Atlas")
        appState.beginOpeningBotChat(BotZoomArm.roomKey("lobby"))
        XCTAssertNil(appState.botChatCoverBot, "a room tapped after it covers nothing")

        // Two taps on the same bot: the cover stays until the second open
        // ends too (issue 2792).
        let other = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations()).appState
        other.beginOpeningBotChat("atlas", label: "Atlas")
        other.beginOpeningBotChat("atlas", label: "Atlas")
        other.endOpeningBotChat("atlas")
        XCTAssertEqual(other.botChatCoverBot, "atlas", "the second tap is still on its way")
        other.endOpeningBotChat("atlas")
        XCTAssertNil(other.botChatCoverBot)
    }

    /// An earlier tap whose lookup fails after a newer tap took over says
    /// nothing and doesn't go back to the list: the newer chat stays.
    func testASupersededTapsFailedLookupStaysSilent() async {
        let atlasLookup = ControlledSuspension()
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                if profile == "atlas" {
                    await atlasLookup.suspend()
                    throw URLError(.timedOut)
                }
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")
        let scout = makeBot(name: "scout")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        let atlasOpen = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await atlasLookup.waitUntilSuspended()
        let scoutOpened = await harness.appState.openBotChat(for: scout)
        atlasLookup.resume()
        let atlasOpened = await atlasOpen.value

        XCTAssertTrue(scoutOpened)
        XCTAssertFalse(atlasOpened)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "scout")
        XCTAssertFalse(harness.appState.showSidebar, "the newer chat stays on screen")
        XCTAssertNil(harness.appState.errorMessage, "the superseded lookup's failure says nothing")
        XCTAssertNil(harness.appState.botsListNotice)
    }

    /// A Bot Chat whose open fails after Bots pushed its screen goes back to
    /// the list, rather than leave the chat open before under the tapped
    /// bot; beside a chat on a wide window, nothing was pushed and the chat
    /// there stays.
    func testAFailedOpenFromBotsGoesBackToTheList() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            findBotChat: { _, _ in throw URLError(.timedOut) }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        XCTAssertFalse(harness.appState.showSidebar, "the list closes and the shell pushes the chat")
        let opened = await harness.appState.openBotChatFromList(atlas)
        XCTAssertFalse(opened)
        XCTAssertTrue(harness.appState.showSidebar, "back on the list it was tapped in")
        XCTAssertNotNil(harness.appState.botsListNotice, "and the list says why")
        XCTAssertNil(harness.appState.errorMessage, "not the composer that went")
        XCTAssertNil(harness.appState.botChatOpening)
        XCTAssertNil(harness.appState.botChatOnItsWay)

        harness.appState.botsListNotice = nil
        harness.appState.showSidebar = false
        harness.appState.beginOpeningBotChat(atlas.name)
        let openedBeside = await harness.appState.openBotChatFromList(atlas)
        XCTAssertFalse(openedBeside)
        XCTAssertFalse(harness.appState.showSidebar, "a chat shown beside the list before stays")
        XCTAssertNotNil(harness.appState.errorMessage, "and its composer says why")
        XCTAssertNil(harness.appState.botsListNotice)
    }

    /// A tap superseded after its lookup, while it creates the bot's chat,
    /// says nothing over the newer chat when that create fails either.
    func testASupersededTapsFailedCreateStaysSilent() async {
        let atlasCreate = ControlledSuspension()
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                profile == "atlas" ? [] : [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            },
            createBotChat: { _, _ in
                await atlasCreate.suspend()
                throw URLError(.timedOut)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")
        let scout = makeBot(name: "scout")

        let atlasOpen = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatOutcome(for: atlas)
        }
        await atlasCreate.waitUntilSuspended()
        let scoutOpened = await harness.appState.openBotChat(for: scout)
        atlasCreate.resume()
        let atlasOutcome = await atlasOpen.value

        XCTAssertTrue(scoutOpened)
        XCTAssertEqual(atlasOutcome, .superseded)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "scout")
        XCTAssertNil(harness.appState.errorMessage, "the superseded create's failure says nothing")
    }

    /// Two taps on one bot from the list share its open: both open, and
    /// once both end nothing covers the chat.
    func testTwoListTapsOnOneBotBothOpenIt() async {
        let lookup = ControlledSuspension()
        var resumes = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                resumes += 1
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                await lookup.suspend()
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        let first = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await lookup.waitUntilSuspended()
        XCTAssertTrue(harness.appState.botChatCoversOpenChat)
        harness.appState.beginOpeningBotChat(atlas.name)
        let second = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await Task.yield()
        lookup.resume()
        let firstOpened = await first.value
        let secondOpened = await second.value

        XCTAssertTrue(firstOpened)
        XCTAssertTrue(secondOpened)
        XCTAssertEqual(resumes, 1, "one flight")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertFalse(harness.appState.showSidebar)
        XCTAssertFalse(harness.appState.botChatCoversOpenChat)
        XCTAssertNil(harness.appState.botsListNotice)
    }

    /// A second tap on a bot whose open is out joins it; a navigation that
    /// then takes over uncovers what shows, that tap's mark included.
    func testANavigationUncoversAJoinedTapsMark() async {
        let lookup = ControlledSuspension()
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                await lookup.suspend()
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        let open = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await lookup.waitUntilSuspended()
        harness.appState.beginOpeningBotChat(atlas.name)
        XCTAssertTrue(harness.appState.botChatCoversOpenChat)
        _ = harness.appState.beginExplicitChatViewportTransition()
        XCTAssertFalse(harness.appState.botChatCoversOpenChat, "the second tap's mark covers nothing now")
        lookup.resume()
        let opened = await open.value
        harness.appState.endOpeningBotChat(atlas.name)
        XCTAssertFalse(opened)
        XCTAssertFalse(harness.appState.botChatCoversOpenChat)
    }

    /// A newer navigation, a tap or not, leaves its chat uncovered while an
    /// earlier tap's lookup is still out: only the latest open covers.
    func testAnEarlierTapStillOutDoesNotCoverTheNewerChat() async {
        let atlasLookup = ControlledSuspension()
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                if profile == "atlas" { await atlasLookup.suspend() }
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")
        let scout = makeBot(name: "scout")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        let atlasOpen = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await atlasLookup.waitUntilSuspended()
        XCTAssertTrue(harness.appState.botChatCoversOpenChat)
        // A navigation that isn't a tap (a notification, a widget) takes
        // over and uncovers what shows: Atlas's mark covers nothing now.
        _ = harness.appState.beginExplicitChatViewportTransition()
        XCTAssertFalse(harness.appState.botChatCoversOpenChat)
        harness.appState.beginOpeningBotChat(scout.name)
        let scoutOpened = await harness.appState.openBotChatFromList(scout)

        XCTAssertTrue(scoutOpened)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "scout")
        XCTAssertFalse(harness.appState.botChatCoversOpenChat, "Scout's chat shows while Atlas's lookup is out")
        atlasLookup.resume()
        let atlasOpened = await atlasOpen.value
        XCTAssertFalse(atlasOpened)
        XCTAssertFalse(harness.appState.botChatCoversOpenChat)
    }

    /// Back to the list while a Bot Chat is on its way stands its open
    /// down: it doesn't land behind the list.
    func testBackToTheListStandsAComingBotChatDown() async {
        let lookup = ControlledSuspension()
        var resumes = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                resumes += 1
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                await lookup.suspend()
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")

        harness.appState.showSidebar = true
        harness.appState.beginOpeningBotChat(atlas.name)
        let open = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatFromList(atlas)
        }
        await lookup.waitUntilSuspended()
        XCTAssertNotNil(harness.appState.botChatOnItsWay)
        // Only hiding the screen (a tab switch) leaves the open to land.
        harness.appState.showSidebar = true
        XCTAssertNotNil(harness.appState.botChatOnItsWay)
        // The shell's pop of the chat's screen.
        harness.appState.standDownBotChatOnItsWay()
        XCTAssertNil(harness.appState.botChatOnItsWay, "Back took the cover away")
        lookup.resume()
        let opened = await open.value

        XCTAssertFalse(opened)
        XCTAssertEqual(resumes, 0, "the stood-down open opens nothing")
        XCTAssertNil(harness.appState.activeBotChatProfile)
        XCTAssertTrue(harness.appState.showSidebar)
        XCTAssertNil(harness.appState.botsListNotice, "standing down is no failure")
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// Issue 4354: while another chat opens, the chat on screen (A) is
    /// hidden until the coming chat (B) replaces it, never drawn under B's
    /// spinner, and B's own rows are what shows once it lands.
    func testAnotherBotsChatOnItsWayHidesTheChatOnScreenUntilItLands() async {
        let lookup = ControlledSuspension()
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [ChatMessage(id: "b-reply", role: .assistant, content: "B's own reply", timestamp: "3")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                await lookup.suspend()
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.activeSessionId = "chat-a"
        harness.appState.messages = [
            ChatMessage(id: "a-question", role: .user, content: "A's question", timestamp: "1"),
            ChatMessage(id: "a-reply", role: .assistant, content: "A's reply", timestamp: "2")
        ]
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat)

        let atlas = makeBot(name: "atlas")
        let open = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatOutcome(for: atlas)
        }
        await lookup.waitUntilSuspended()
        XCTAssertTrue(harness.appState.chatScreenAwaitsAnotherChat, "A is hidden while Atlas's chat opens")
        XCTAssertEqual(harness.appState.chatScreenOpening?.target, .botChat("atlas"))
        XCTAssertEqual(
            harness.appState.composerAction(hasText: true, hasAttachments: false), .unavailable,
            "nothing typed now goes to the hidden chat"
        )

        lookup.resume()
        let outcome = await open.value

        XCTAssertEqual(outcome, .opened)
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat, "B's chat replaced A")
        XCTAssertNil(harness.appState.chatScreenOpening)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        let shown = harness.appState.chatRowsOnScreen.map(\.id)
        XCTAssertTrue(shown.contains("b-reply"))
        XCTAssertFalse(shown.contains("a-question") || shown.contains("a-reply"), "none of A's rows in B")
    }

    /// A route that switches profile to open its chat (a tap on another
    /// profile's chat in All, a link, a push) keeps the chat view saying
    /// it's opening through the switch, which puts the profile's last chat
    /// up below: that chat showed for 2.6 s first on Gridania (Furina's Bot
    /// Chat under a Raiden chat's tap, 2026-12-17). The note goes once the
    /// route's own open replaces the chat, or when the route ends without
    /// it, and Back still stands the open down meanwhile.
    func testARoutesProfileSwitchKeepsTheChatItOpensComing() async throws {
        let harness = makeBotHarness(lifecycleOperations: .live)
        let appState = harness.appState
        appState.activeSessionId = "chat-a"
        appState.messages = [ChatMessage(id: "a-reply", role: .assistant, content: "A's reply", timestamp: "1")]

        let toB = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["chat-b"]), generation: toB)
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat)
        // The switch: held, then its replacement puts the profile's last chat up.
        appState.holdChatScreenOpeningThroughSwitch(generation: toB)
        appState.markChatViewportReplacement()
        appState.activeSessionId = "profiles-last-chat"
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat, "the profile's last chat stays hidden")
        // The switch's sync of that chat replaces nothing of the route's.
        appState.markChatViewportReplacement()
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat)
        // The switch's chat laid out: the route's transition waits on.
        appState.noteChatViewportTranscriptReplacement()
        XCTAssertNotNil(appState.chatViewportTransition?.expectedTranscriptRevision)
        // The route's own open of B lets go of it, and of what the switch's
        // chat laid out, so an open that fails here can still finish.
        appState.markChatViewportReplacement(opensNotedChat: true)
        XCTAssertNil(appState.chatScreenOpening)
        XCTAssertNil(appState.chatViewportTransition?.expectedTranscriptRevision)
        appState.finishChatViewportTransitionIfNoTranscriptReplacement(generation: toB)
        XCTAssertNil(appState.chatViewportTransition, "a failed open doesn't leave the viewport frozen")
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat)

        // A route that ends without opening B shows what its switch put up.
        let toC = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["chat-c"]), generation: toC)
        appState.holdChatScreenOpeningThroughSwitch(generation: toC)
        appState.markChatViewportReplacement()
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat)
        // The switch's chat lays out: that settles nothing of the route's.
        appState.noteChatViewportTranscriptReplacement()
        let laidOut = try XCTUnwrap(appState.chatViewportTransition)
        appState.chatViewportLayoutDidSettle(
            sessionKey: try XCTUnwrap(laidOut.expectedSessionKey),
            transitionGeneration: toC,
            transcriptRevision: try XCTUnwrap(laidOut.expectedTranscriptRevision),
            renderRevision: 1,
            receivedScopedPreference: true
        )
        XCTAssertEqual(appState.chatViewportTransition?.generation, toC, "the route's transition waits on its own chat")
        XCTAssertTrue(appState.chatScreenAwaitsAnotherChat)
        // The route ends without opening C.
        appState.endNotificationOpenAttempt(id: UUID(), transitionGeneration: toC)
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat)
        XCTAssertNil(appState.chatViewportTransition, "the chat the switch put up isn't left frozen")

        // The profile's last chat is the one the route opens: nothing hides.
        let toLast = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["profiles-last-chat"]), generation: toLast)
        appState.holdChatScreenOpeningThroughSwitch(generation: toLast)
        appState.markChatViewportReplacement()
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat)
        appState.finishChatViewportTransition(generation: toLast)

        // Back during the switch's wait stands the route's open down.
        let toD = appState.beginExplicitChatViewportTransition()
        appState.noteChatScreenOpening(.chat(["chat-d"]), generation: toD)
        appState.holdChatScreenOpeningThroughSwitch(generation: toD)
        appState.markChatViewportReplacement()
        appState.standDownChatOpenOnItsWay()
        XCTAssertFalse(appState.chatScreenAwaitsAnotherChat)
        XCTAssertFalse(appState.chatViewportTransitionIsCurrent(generation: toD), "the route's open is superseded")
    }

    /// Issue 4354: Back from the coming chat's screen before it replaced
    /// the chat it leaves stands its open down, so it can't land later and
    /// push the screen back over the list with A on it. A shows again,
    /// as it was; a navigation to the chat already on screen hides nothing.
    func testBackStandsDownAChatOpenThatHasntReplacedTheChatOnScreen() async {
        let lookup = ControlledSuspension()
        var resumes = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                resumes += 1
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                await lookup.suspend()
                return [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.activeSessionId = "chat-a"
        harness.appState.messages = [ChatMessage(id: "a-reply", role: .assistant, content: "A's reply", timestamp: "1")]

        // A link or push naming its chat: another chat is hidden behind it,
        // the chat on screen isn't.
        let toB = harness.appState.beginExplicitChatViewportTransition()
        harness.appState.noteChatScreenOpening(.chat(["chat-b"]), generation: toB)
        XCTAssertTrue(harness.appState.chatScreenAwaitsAnotherChat)
        harness.appState.standDownChatOpenOnItsWay()
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat)
        XCTAssertFalse(harness.appState.chatViewportTransitionIsCurrent(generation: toB), "the link's open is superseded")
        let toA = harness.appState.beginExplicitChatViewportTransition()
        harness.appState.noteChatScreenOpening(.chat(["chat-a"]), generation: toA)
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat, "a link to the chat on screen hides nothing")
        harness.appState.finishChatViewportTransition(generation: toA)

        // A Bot Chat on its way, its lookup still out, popped by Back.
        harness.appState.showSidebar = false
        let atlas = makeBot(name: "atlas")
        let open = Task { @MainActor [appState = harness.appState] in
            await appState.openBotChatOutcome(for: atlas)
        }
        await lookup.waitUntilSuspended()
        XCTAssertTrue(harness.appState.chatScreenAwaitsAnotherChat)
        harness.appState.standDownChatOpenOnItsWay()
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat, "A shows again under the list")
        lookup.resume()
        let outcome = await open.value

        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(resumes, 0, "the stood-down open opens nothing")
        XCTAssertEqual(harness.appState.activeSessionId, "chat-a")
        XCTAssertEqual(harness.appState.chatRowsOnScreen.map(\.id), ["a-reply"])
        XCTAssertNil(harness.appState.errorMessage, "standing down is no failure")
    }

    /// A workstream tapped in the bar is the open chat before Hermes has
    /// sent it. Back meanwhile leaves the screen for good: the open lands
    /// under the list rather than push the workstream back over it. A plain
    /// chat's link does the same (issue 5365). With no Back, an open still
    /// comes forward over a list, as a link's does.
    func testBackWhileAWorkstreamOpensStaysOnTheList() async throws {
        let resume = ControlledSuspension()
        var asked: Set<String> = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                // An open that resumes a second time (no history to read)
                // waits on its first alone.
                if asked.insert(id).inserted { await resume.suspend() }
                return SessionResumeResult(
                    sessionId: id, storedSessionId: id,
                    messages: [ChatMessage(id: "\(id)-reply", role: .assistant, content: "Done", timestamp: "1")],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        let appState = harness.appState
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(response: [
            "ok": true, "policy": "strict", "bot": "Atlas", "bot_chat": "botchat",
            "counts": ["working": 2, "needs_you": 0, "ready": 0, "waiting": 0],
            "work": ["1", "2"].map {
                ["ref": "W\($0)", "kind": "workstream", "status": "running", "title": "Job \($0)",
                 "session_id": "work\($0)", "closed": false, "actions": ["send"]] as [String: Any]
            },
        ], profile: "default")))
        func landed(_ id: String) async {
            let deadline = Date().addingTimeInterval(5)
            while appState.explicitSessionOpenRequestID != nil || appState.messages.first?.id != "\(id)-reply",
                  Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(appState.messages.first?.id, "\(id)-reply", "\(id) landed")
        }

        appState.showSidebar = false
        appState.openLinkedSession("work1", unavailable: "gone")
        await resume.waitUntilSuspended()
        XCTAssertEqual(appState.activeSessionId, "work1", "on screen before Hermes sent it")
        // Back: the shell shows the list and says the screen was left.
        appState.showSidebar = true
        appState.noteChatScreenLeft()
        appState.standDownBotChatOnItsWay()
        appState.standDownChatOpenOnItsWay()
        resume.resume()
        await landed("work1")
        // The open's own last step, after its task's value.
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(appState.showSidebar, "Back stands")

        appState.sessions = [makeSessionSummary(id: "plain", title: "Trip")]
        appState.showSidebar = false
        appState.openLinkedSession("plain", unavailable: "gone")
        await resume.waitUntilSuspended()
        appState.showSidebar = true
        appState.noteChatScreenLeft()
        resume.resume()
        await landed("plain")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(appState.showSidebar, "Back stands for a plain chat's link")

        appState.openLinkedSession("work2", unavailable: "gone")
        await resume.waitUntilSuspended()
        resume.resume()
        await landed("work2")
        let forward = Date().addingTimeInterval(5)
        while appState.showSidebar, Date() < forward { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(appState.showSidebar, "a later open comes forward over the list")
        appState.activeSessionId = nil
    }

    /// Issue 4458: another combined dashboard's chat is another chat, even
    /// under the id on screen; an open that already replaced
    /// the chat isn't stood down by Back; and the voice message refusal
    /// names the chat on its way.
    func testAnotherDashboardsChatOpeningHidesTheChatAndSaysWhyVoiceWaits() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(sessionId: "chat-a", storedSessionId: nil, messages: [],
                                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)]))
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in [] }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.activeSessionId = "chat-a"

        let sameChat = harness.appState.beginExplicitChatViewportTransition()
        harness.appState.noteChatScreenOpening(.chat(["chat-a"]), generation: sameChat)
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat, "the chat on screen")
        harness.appState.finishChatViewportTransition(generation: sameChat)

        let elsewhere = harness.appState.beginExplicitChatViewportTransition()
        harness.appState.noteChatScreenOpening(.chat(["chat-a"]), generation: elsewhere, dashboardID: UUID())
        XCTAssertTrue(harness.appState.chatScreenAwaitsAnotherChat, "the same id on another combined dashboard")
        XCTAssertEqual(
            harness.appState.voiceMessageUnavailableReason,
            AppLocalization.string("Voice messages send once the chat you opened is on screen.", table: .voice)
        )

        harness.appState.markChatViewportReplacement()
        XCTAssertFalse(harness.appState.chatScreenAwaitsAnotherChat)
        harness.appState.standDownChatOpenOnItsWay()
        XCTAssertTrue(
            harness.appState.chatViewportTransitionIsCurrent(generation: elsewhere),
            "an open that replaced the chat lands under the list"
        )
        harness.appState.finishChatViewportTransition(generation: elsewhere)
    }

    /// A tap made while Conduit is still connecting (a cold launch's first
    /// seconds) waits for the connection under the chat's cover and then
    /// opens, rather than fail at once and pop the pushed screen back to
    /// the list (2026-11-18, device log: the first tap's open failed 1.8 s
    /// after launch). Once the wait is out it fails as before, with its
    /// notice; with no connection being made it fails at once.
    func testAListTapWhileConnectingWaitsForTheConnectionAndOpens() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")] }
        ))
        let appState = harness.appState
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")
        appState.isConnected = false
        appState.isConnecting = true

        appState.showSidebar = true
        appState.beginOpeningBotChat(atlas.name, label: atlas.displayLabel)
        let open = Task { @MainActor in await appState.openBotChatFromList(atlas) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(appState.showSidebar, "still pushed while it waits")
        XCTAssertEqual(appState.botChatCoverBot, "atlas", "covered while it waits")
        XCTAssertNil(appState.botsListNotice)
        appState.isConnected = true
        appState.isConnecting = false
        let opened = await open.value
        XCTAssertTrue(opened)
        XCTAssertFalse(appState.showSidebar)
        XCTAssertEqual(appState.activeBotChatProfile, "atlas")
        XCTAssertNil(appState.botsListNotice)

        // The wait runs out: the tap fails as before, back to the list.
        appState.isConnected = false
        appState.isConnecting = true
        appState.showSidebar = true
        appState.beginOpeningBotChat(atlas.name, label: atlas.displayLabel)
        let timedOut = await appState.openBotChatFromList(atlas, connectionWait: .milliseconds(50))
        XCTAssertFalse(timedOut)
        XCTAssertTrue(appState.showSidebar)
        XCTAssertEqual(appState.botsListNotice, AppState.connectToChatWithBotsMessage)

        // Nothing connecting (offline): it fails at once.
        appState.botsListNotice = nil
        appState.isConnecting = false
        appState.showSidebar = true
        appState.beginOpeningBotChat(atlas.name, label: atlas.displayLabel)
        let offline = await appState.openBotChatFromList(atlas, connectionWait: .seconds(30))
        XCTAssertFalse(offline)
        XCTAssertEqual(appState.botsListNotice, AppState.connectToChatWithBotsMessage)
    }

    /// A link's or card's Bot Chat open made while Conduit connects waits
    /// for the connection, as a list's tap does, and a newer link takes over.
    func testALinkedBotChatWhileConnectingWaitsForTheConnection() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, profile in
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")] }
        ))
        let appState = harness.appState
        appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        appState.botRoster = [makeBot(name: "atlas"), makeBot(name: "nova")]
        appState.isConnected = false
        appState.isConnecting = true

        func waitUntil(_ condition: @MainActor () -> Bool) async {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let before = appState.botChatOpenRequests
        appState.openLinkedBotChat("nova")
        appState.openLinkedBotChat("atlas")
        // Both links are waiting (each counted its request) before the
        // connection comes up.
        await waitUntil { appState.botChatOpenRequests == before + 2 }
        XCTAssertEqual(appState.botChatOpenRequests, before + 2)
        XCTAssertNil(appState.errorMessage, "no notice while it waits")
        appState.isConnected = true
        appState.isConnecting = false
        await waitUntil { appState.activeBotChatProfile == "atlas" }
        XCTAssertEqual(appState.activeBotChatProfile, "atlas", "the newer link opens")
        XCTAssertNil(appState.errorMessage)

        // Back, or a navigation of its own, while a link waits stands it
        // down: nothing opens once connected (issue 2792).
        let leaves: [@MainActor () -> Void] = [
            { appState.standDownBotChatOnItsWay() },
            { _ = appState.beginExplicitChatViewportTransition() },
        ]
        for leave in leaves {
            appState.isConnected = false
            appState.isConnecting = true
            appState.openLinkedBotChat("nova")
            await waitUntil { appState.linkedBotChatWaitingRequest != nil }
            XCTAssertNotNil(appState.linkedBotChatWaitingRequest, "waiting for the connection")
            leave()
            appState.isConnected = true
            appState.isConnecting = false
            await waitUntil { appState.linkedBotChatWaitingRequest == nil }
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(appState.activeBotChatProfile, "atlas", "the left link never opens")
        }

        // A combined tap's link carries the tap's own request: a newer one
        // since stands it down, and it counts none of its own.
        let counted = appState.botChatOpenRequests
        appState.openLinkedBotChat("nova", counted: counted - 1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(appState.botChatOpenRequests, counted, "a stale request counts nothing")
        XCTAssertEqual(appState.activeBotChatProfile, "atlas")
        appState.openLinkedBotChat("nova", counted: counted)
        await waitUntil { appState.activeBotChatProfile == "nova" }
        XCTAssertEqual(appState.activeBotChatProfile, "nova", "its own request opens it")

        // Nothing connecting (offline): it says so at once.
        appState.isConnected = false
        appState.openLinkedBotChat("nova")
        await waitUntil { appState.errorMessage != nil }
        XCTAssertEqual(appState.errorMessage, AppState.connectToChatWithBotsMessage)
    }

    /// A failed open whose list still shows (it never closed over a chat)
    /// says why on the list: no composer is there to say it.
    func testAFailedOpenWithTheListShowingSaysWhyThere() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            findBotChat: { _, _ in throw URLError(.timedOut) }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let atlas = makeBot(name: "atlas")

        harness.appState.showSidebar = true
        let opened = await harness.appState.openBotChatFromList(atlas)

        XCTAssertFalse(opened)
        XCTAssertTrue(harness.appState.showSidebar)
        XCTAssertEqual(
            harness.appState.botsListNotice,
            "Could not check Atlas's Bot Chat — not starting a new chat."
        )
        XCTAssertNil(harness.appState.errorMessage)

        // A retry that fails the same way, while that same text still
        // shows, keeps its own explanation rather than the generic line
        // (issue 2079).
        harness.appState.botsListNotice = nil
        harness.appState.errorMessage = "Could not check Atlas's Bot Chat — not starting a new chat."
        harness.appState.showSidebar = true
        let retried = await harness.appState.openBotChatFromList(atlas)
        XCTAssertFalse(retried)
        XCTAssertEqual(
            harness.appState.botsListNotice,
            "Could not check Atlas's Bot Chat — not starting a new chat."
        )
    }

    /// A bot whose profile this gateway doesn't serve says what to do about
    /// it, not that its Bot Chat couldn't be checked (issue 5233).
    func testABotOnAProfileTheGatewayDoesNotServeSaysWhatToDo() async {
        let refusal = RpcError(code: 4001, message: "profile_mismatch", reason: "profile_mismatch", method: "session.list")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            findBotChat: { _, _ in throw refusal }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.showSidebar = true

        let opened = await harness.appState.openBotChatFromList(makeBot(name: "atlas"))

        XCTAssertFalse(opened)
        XCTAssertEqual(harness.appState.botsListNotice, refusal.localizedDescription)
        XCTAssertTrue(harness.appState.botsListNotice?.contains("hermes gateway migrate --multiplex") == true)
    }

    /// #442: going atlas → scout → atlas used to leave scout's chat as the
    /// open atlas chat's durable identity (Bot Chats have no catalog row to
    /// correct it). The next preserve-current sync — the one a follow-up send
    /// runs — then resumed scout's chat under atlas's header, and the message
    /// went to the wrong bot.
    func testPreserveCurrentSyncAfterSwitchingBackKeepsTheReopenedBotChat() async {
        var resumes: [(id: String, profile: String?)] = []
        var runtimeCounter = 0
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumes.append((id, profile))
                runtimeCounter += 1
                let bot = profile ?? "default"
                return SessionResumeResult(
                    sessionId: "\(bot)-runtime-\(runtimeCounter)",
                    storedSessionId: "\(bot)-chat",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "\(profile)-chat", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let atlas = makeBot(name: "atlas")
        let openedAtlas = await harness.appState.openBotChat(for: atlas)
        let openedScout = await harness.appState.openBotChat(for: makeBot(name: "scout"))
        let reopenedAtlas = await harness.appState.openBotChat(for: atlas)
        XCTAssertTrue(openedAtlas)
        XCTAssertTrue(openedScout)
        XCTAssertTrue(reopenedAtlas)
        XCTAssertEqual(harness.appState.activeSessionId, "atlas-runtime-3")
        XCTAssertEqual(harness.appState.activeChatScrollSessionIdentity.canonicalSessionID, "atlas-chat")
        XCTAssertFalse(harness.appState.activeChatScrollSessionIdentity.contains("scout-chat"))

        await harness.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumes.count, 4, "three opens and one sync, nothing else")
        XCTAssertEqual(resumes.last?.id, "atlas-chat", "the sync resumes the chat on screen")
        XCTAssertEqual(resumes.last?.profile, "atlas")
        XCTAssertEqual(harness.appState.activeSessionId, "atlas-runtime-4")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Atlas")
    }

    /// The durable selection is state written by earlier builds: a bare session
    /// id with no kind. When positive bot evidence (the roster loaded at
    /// connect) attributes that id to a Bot Chat, restoring it as an ordinary
    /// conversation of the workspace — which is what the pre-type code did, and
    /// what reopens a bot session from a workspace with no Bots surface in
    /// sight — must not happen; the conversation restores AS a Bot Chat, scoped
    /// to the bot's profile and labelled with the bot's name.
    func testLegacyStoredSelectionNamingBotChatRestoresAsBotSession() async {
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-1", for: "default")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [self.makeSessionSummary(id: "ordinary-new", title: "Design review")]
                },
                openSessionWithProfile: { _, id, _, profile in
                    resumedIDs.append(id)
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id == "stored-1" ? "runtime-1" : id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-1")],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // The connect sequence's roster load, which is what supplies the
        // evidence that the stored id is a bot's canonical chat.
        await harness.appState.refreshBotRoster()
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["stored-1"], "the stored conversation is still preferred")
        XCTAssertEqual(
            resumedProfiles,
            ["atlas"],
            "and it resumes against the BOT's profile — the workspace profile cannot see it"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.kind,
            SessionReference.Kind.bot,
            "the legacy id-only selection is upgraded to a typed reference"
        )
    }

    /// Both surfaces exist at once, and the BOT chat is the newer conversation.
    /// The workspace still restores its own newest conversation: a bot chat is
    /// not part of the Sessions surface, so "continue where I left off" must
    /// not open one. The reserved canonical title alone is enough here (the
    /// cold-launch case, with no roster loaded).
    func testAutomaticReturnPrefersNewestOrdinarySessionOverNewerBotChat() async {
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in
                [
                    self.makeSessionSummary(
                        id: "runtime-bot",
                        title: BotMode.canonicalChatTitle,
                        storedID: "stored-bot",
                        lastActivityAt: 300
                    ),
                    self.makeSessionSummary(id: "ordinary-new", title: "Design review", lastActivityAt: 200)
                ]
            },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumedProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        XCTAssertTrue(harness.appState.botRoster.isEmpty, "a cold launch carries no roster")

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["ordinary-new"], "the newest BOT chat is never the workspace's conversation")
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-new")
        XCTAssertEqual(harness.store.lastSession(for: "default")?.kind, SessionReference.Kind.dashboard)
    }

    /// Same shape, opposite ordering: the ordinary conversation is older than
    /// the bot chat, and the bot chat's own title no longer reads "Bot Chat"
    /// (a compaction moved the conversation to a lineage tip). The roster's
    /// canonical registry is what excludes the row, so the workspace still
    /// restores its own newest conversation.
    func testOwnershipEvidenceExcludesUntitledBotChatFromOrdinarySelection() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in
                [
                    self.makeSessionSummary(id: "runtime-tip", title: "Weekly digest", lastActivityAt: 400),
                    self.makeSessionSummary(id: "ordinary-old", title: "Design review", lastActivityAt: 100)
                ]
            },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "atlas", canonicalID: "stored-1", resolvedID: "runtime-tip")],
                    supportsBotProtocol: false
                )
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedIDs,
            ["ordinary-old"],
            "a canonical chat's lineage tip is excluded by registry identity, not only by title"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-old")
    }

    /// Foregrounding while a normal conversation is on screen: the conversation
    /// stays, and nothing about Bot Mode leaks into the selection even though a
    /// newer bot chat sits in the same catalog.
    func testForegroundPreservesActiveNormalSession() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in
                [
                    self.makeSessionSummary(
                        id: "runtime-bot",
                        title: BotMode.canonicalChatTitle,
                        storedID: "stored-bot",
                        lastActivityAt: 900
                    ),
                    self.makeSessionSummary(id: "ordinary-visible", title: "Design review", lastActivityAt: 100)
                ]
            },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [makeSessionSummary(id: "ordinary-visible", title: "Design review")]
        harness.appState.activeSessionId = "ordinary-visible"

        await harness.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["ordinary-visible"], "the visible conversation is repaired, not replaced")
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-visible")
        XCTAssertEqual(harness.store.lastSession(for: "default")?.kind, SessionReference.Kind.dashboard)
        XCTAssertNil(harness.appState.botConversationProfileForTesting("ordinary-visible"))
    }

    /// Foregrounding while a Bot Chat is on screen: the exact conversation
    /// survives, still as a Bot Chat — resumed against the bot's profile, still
    /// labelled with the bot's name, and still recorded as a `.bot` reference.
    func testForegroundPreservesActiveBotSessionAsBotSession() async {
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "runtime-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, profile in
                    resumedIDs.append(id)
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // A cold launch restored the Bot Chat's reference: identity, type, and
        // label all survive the relaunch.
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Scout")
        XCTAssertEqual(harness.appState.botConversationProfileForTesting("runtime-1"), "atlas")

        await harness.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["runtime-1"])
        XCTAssertEqual(resumedProfiles, ["atlas"], "the foreground refresh addresses the bot's profile")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Scout")
        XCTAssertEqual(harness.store.lastSession(for: "default")?.kind, SessionReference.Kind.bot)
    }

    /// A room member known only by name ("Atlas") is the bot titled Atlas,
    /// not an unnamed bot whose id capitalizes to it; its id still finds it.
    func testRoomMemberNameMatchesABotsOwnNameBeforeAnIdCapitalized() async {
        let unnamed = makeBot(name: "atlas")
        let titled = makeBot(name: "atlas-2", botTitle: "Atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            botRoster: { _ in BotRosterSnapshot(bots: [unnamed, titled], supportsBotProtocol: true) }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.groupMemberBot(nil, name: "Atlas")?.name, "atlas-2")
        XCTAssertEqual(harness.appState.groupMemberBot(nil, name: "atlas")?.name, "atlas")
    }

    /// A Bot Chat saved before #1448 with its bot's id as its label: the
    /// relaunch names the bot by its id capitalized, in the header and on its
    /// replies, as the Bots list does.
    func testRestoredBotChatSavedWithItsIdAsLabelCapitalizesIt() async {
        let harness = makeBotHarness(configureDefaults: { defaults in
            ChatResumeStore(defaults: defaults).setLastSession(
                .bot(botName: "atlas", label: "atlas", sessionID: "runtime-1"),
                for: "default"
            )
        }, lifecycleOperations: ChatResumeLifecycleOperations(refreshContext: { _, _ in }))
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeSessionTitle, "Atlas")
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Atlas")
    }

    /// "Continue where I left off" prefers the stored conversation even when it
    /// is NOT the globally newest one — the stored selection is the user's last
    /// position, not a ranking.
    func testAutomaticReturnPrefersStoredSessionOverNewestCatalogRow() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("ordinary-stored", for: "default")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [
                        self.makeSessionSummary(id: "ordinary-newest", title: "Newest", lastActivityAt: 900),
                        self.makeSessionSummary(id: "ordinary-stored", title: "Where I left off", lastActivityAt: 100)
                    ]
                },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["ordinary-stored"])
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-stored")
    }

    /// Issue 5227: a Bot Chat opened before this connection's bots were read
    /// (a push, a link) went out in the dashboard's profile, where Hermes has
    /// no such chat. The bots are read and it opens in its bot's.
    func testABotChatRefusedInTheDashboardsProfileOpensInItsBots() async {
        var asked: [String] = []
        weak var loading: AppState?
        let bot = makeBot(name: "atlas", canonicalID: "stored-atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                asked.append("\(id):\(profile ?? "nil")")
                guard profile == "atlas" else {
                    throw RpcError(code: 4007, message: "session not found")
                }
                return SessionResumeResult(
                    sessionId: "runtime-atlas",
                    storedSessionId: "stored-atlas",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            loadBotRoster: { loading?.botRoster = [bot] }
        ))
        loading = harness.appState
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        let opened = await harness.appState.requestOpenSession("stored-atlas").value

        XCTAssertTrue(opened)
        XCTAssertEqual(asked, ["stored-atlas:nil", "stored-atlas:atlas"])
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// The stored conversation was deleted while the app was away: the 4007
    /// answer drops it and the replacement is chosen by the AUTHORITATIVE
    /// activity instant — not by list position, which merges cached rows behind
    /// live ones and can carry a stale row first.
    func testDeletedStoredSessionFallsBackToNewestByTimestampNotListOrder() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("ordinary-deleted", for: "default")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    // List order deliberately puts the older row first.
                    [
                        self.makeSessionSummary(id: "ordinary-older", title: "Older", lastActivityAt: 100),
                        self.makeSessionSummary(id: "ordinary-newer", title: "Newest", lastActivityAt: 500)
                    ]
                },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    if id == "ordinary-deleted" {
                        throw RpcError(code: 4007, message: "session not found")
                    }
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedIDs,
            ["ordinary-deleted", "ordinary-newer"],
            "the deleted conversation is dropped once, then the newest conversation is chosen"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-newer")
        XCTAssertEqual(harness.store.lastSessionID(for: "default"), "ordinary-newer")
    }

    /// A workspace switch restores THAT workspace's conversation, with its own
    /// kind: a Bot Chat recorded under a workspace comes back as a Bot Chat
    /// scoped to its bot, and an ordinary conversation of another workspace
    /// never inherits a bot scope.
    func testWorkspaceRestorationKeepsEachContextsSessionKind() async {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                let store = ChatResumeStore(defaults: defaults)
                store.setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
                store.setLastSessionID("work-session", for: "work")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(refreshContext: { _, _ in })
        )

        // What `switchProfile` and cold launch both call.
        harness.appState.restoreActiveSessionState(for: "work")
        XCTAssertEqual(harness.appState.activeSessionId, "work-session")
        XCTAssertNil(
            harness.appState.botConversationProfileForTesting("work-session"),
            "an ordinary conversation never inherits a bot profile scope"
        )

        harness.appState.restoreActiveSessionState(for: "default")
        XCTAssertEqual(harness.appState.activeSessionId, "stored-1")
        XCTAssertEqual(
            harness.appState.botConversationProfileForTesting("stored-1"),
            "atlas",
            "the workspace's Bot Chat keeps its bot scope across a workspace switch"
        )
        XCTAssertEqual(harness.appState.activeSessionTitle, "Scout")
    }

    /// `activeProfileSessions` is kept between reads (the V2 chat list asks
    /// for it many times per render); a new catalog, roster or profile still
    /// shows on the next read.
    func testActiveProfileSessionsFollowsCatalogRosterAndProfileChanges() async {
        let bot = makeBot(name: "atlas", canonicalID: "stored-1")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            botRoster: { _ in
                BotRosterSnapshot(bots: [bot], supportsBotProtocol: true)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        harness.appState.sessions = [
            makeSessionSummary(id: "stored-1", title: "Bot Chat"),
            makeSessionSummary(id: "ordinary", title: "Design review")
        ]
        // Read before the roster arrives: nothing marks the bot's chat yet.
        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["stored-1", "ordinary"])

        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["ordinary"])

        harness.appState.sessions.append(makeSessionSummary(id: "work-1", title: "Plan", profile: "work"))
        harness.appState.sessions.append(makeSessionSummary(id: "later", title: "Later"))
        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["ordinary", "later"])

        harness.appState.setActiveProfileForTesting("work")
        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["work-1"])
    }

    /// The `activeProfileSessions` projection (what the Sessions list renders
    /// and what a workspace considers its own) never carries a bot conversation
    /// — by reserved title or by registry identity — so a restored Bot Chat
    /// cannot reappear as an ordinary row after a workspace switch.
    func testSessionsSurfaceProjectionExcludesBotConversations() async {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-1", resolvedID: "runtime-tip")],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()

        harness.appState.sessions = [
            makeSessionSummary(id: "runtime-tip", title: "Weekly digest"),
            makeSessionSummary(id: "ordinary-1", title: "Design review")
        ]

        XCTAssertEqual(
            harness.appState.activeProfileSessions.map(\.id),
            ["ordinary-1"],
            "the workspace surface keeps only its own conversations"
        )
    }

    /// The mirror of the newer-bot-chat case: with the ORDINARY conversation
    /// newest, both surfaces still keep to themselves — the workspace restores
    /// its own conversation and never reports a bot conversation as active.
    func testAutomaticReturnPicksTheNewestOrdinaryWhenItIsAlsoNewestOverall() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in
                [
                    self.makeSessionSummary(id: "ordinary-newest", title: "Newest", lastActivityAt: 900),
                    self.makeSessionSummary(
                        id: "runtime-bot",
                        title: BotMode.canonicalChatTitle,
                        storedID: "stored-bot",
                        lastActivityAt: 100
                    )
                ]
            },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["ordinary-newest"])
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-newest")
        XCTAssertNil(harness.appState.botConversationProfileForTesting("ordinary-newest"))
        XCTAssertEqual(harness.store.lastSession(for: "default")?.kind, SessionReference.Kind.dashboard)
    }

    /// A relaunch: a second AppState over the same defaults must restore the
    /// Bot Chat with its TYPE intact — the id, the bot's profile scope, and the
    /// bot's label — instead of an anonymous conversation of the dashboard
    /// profile.
    func testRelaunchRestoresPersistedBotSessionWithItsType() async {
        let suite = "BotModeTests.Relaunch.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create test UserDefaults suite")
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let operations = ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-1",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        )
        let bot = BotProfile(
            name: "atlas",
            botTitle: "Scout",
            displayName: "Atlas",
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: false,
            isPinned: false,
            isHiddenByMeta: false,
            appearanceColor: nil,
            canonicalSession: nil,
            lastActive: nil
        )

        // First launch: the user opens the bot's chat.
        let first = makeBotHarness(reusing: defaults, lifecycleOperations: operations)
        first.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let opened = await first.appState.openBotChat(for: bot)
        XCTAssertTrue(opened)
        XCTAssertEqual(first.store.lastSession(for: "default")?.kind, SessionReference.Kind.bot)

        // Relaunch: a new process reading the same defaults.
        var resumedProfiles: [String?] = []
        let relaunchedOperations = ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in }
        )
        let second = makeBotHarness(reusing: defaults, lifecycleOperations: relaunchedOperations)
        second.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )

        // The DURABLE identity is what a relaunch addresses (the runtime id of
        // the previous process is gone), and it is still the bot's chat.
        XCTAssertEqual(second.appState.activeSessionId, "stored-1")
        XCTAssertEqual(second.appState.activeSessionTitle, "Scout")
        XCTAssertEqual(
            second.appState.botConversationProfileForTesting("stored-1"),
            "atlas",
            "the relaunch restored the conversation's BOT scope, not the dashboard profile's"
        )

        // And the restored conversation still resumes through the bot's profile.
        await second.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )
        XCTAssertEqual(resumedProfiles, ["atlas"])
    }

    // MARK: - review-gate hardening

    /// The resume scope must not depend on this PROCESS having opened the
    /// conversation: a restored Bot Chat's scope also comes from the roster's
    /// canonical registries and from the durable reference itself. With both
    /// the registry and the roster silent, the reference is the last
    /// authority — and without it the resume would address the dashboard
    /// profile store and lose the session.
    func testBotResumeScopeSurvivesRegistryAndRosterLoss() async {
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, profile in
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // The relaunch restored the reference (label and scope included), then
        // the process lost its in-memory registrations: the roster was never
        // loaded for this connection and the registry was cleared.
        XCTAssertEqual(harness.appState.activeSessionId, "stored-1")
        harness.appState.clearBotChatRegistryForTesting()

        await harness.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedProfiles,
            ["atlas"],
            "the durable reference still names the bot profile its RPCs must ride"
        )
    }

    /// The bounded history reads before a send and on a foreground return
    /// address the same store the resume does. With only the in-memory
    /// registry consulted, a restored Bot Chat read the workspace's store,
    /// got 404 and fell back to a resume carrying the whole transcript.
    func testPersistedTailReadsFollowTheResumeScopeAfterRegistryLoss() async {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "stored-1")
        harness.appState.clearBotChatRegistryForTesting()

        XCTAssertNil(
            harness.appState.botConversationProfileForTesting("stored-1"),
            "control: the registry alone no longer knows the chat"
        )
        XCTAssertEqual(
            harness.appState.persistedTailProfileForTesting("stored-1"),
            "atlas",
            "the history read asks the bot's store, as the resume does"
        )
        XCTAssertEqual(
            harness.appState.persistedTailProfileForTesting("ordinary-1"),
            "default",
            "an ordinary chat still reads the workspace's store"
        )
    }

    /// A call from a relaunched Bot Chat is the bot's (issue 4503): with only
    /// the in-memory registry consulted, the call's chat named no profile,
    /// so Local Live opened on the workspace (its voice), the screen named
    /// the workspace and the call was saved as a workspace row of its own.
    func testACallFromARelaunchedBotChatIsTheBots() async {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        XCTAssertEqual(harness.appState.activeSessionId, "stored-1")
        harness.appState.clearBotChatRegistryForTesting()
        XCTAssertNil(harness.appState.botConversationProfileForTesting("stored-1"), "control: the registry alone no longer knows the chat")

        let thread = harness.appState.liveVoiceThreadForOpenChat()
        XCTAssertEqual(thread?.profile, "atlas", "the call's chat is the bot's")
        XCTAssertEqual(harness.appState.callSpeaker(for: thread), "atlas", "so the call speaks as the bot (the profile Local Live's socket names)")
        XCTAssertEqual(
            thread.flatMap { AppState.voiceCallChatProfile(for: $0, profile: "default") }, "atlas",
            "and its save names the bot's profile, where the Bot Chat is kept, not the workspace"
        )

        // A call started there, through the real start.
        harness.appState.voiceBackgroundJobSupervisor.attachLiveThread(thread)
        harness.appState.beginVoiceCallRecordingForTesting(engine: .localLive, turns: [])
        XCTAssertEqual(harness.appState.liveCallSpeaker, "atlas", "the start makes the bot the call's speaker")
        XCTAssertEqual(harness.appState.liveCallHeaderProfile, "atlas", "the call screen names the bot")
        // The bot couldn't start the mode: the call falls back to the
        // workspace's voice but is still in the bot's chat.
        harness.appState.liveCallSpeaker = nil
        XCTAssertEqual(harness.appState.liveCallHeaderProfile, "atlas", "a start that fell back still names the bot")
        harness.appState.finishVoiceCallRecording()
        harness.appState.voiceBackgroundJobSupervisor.detachLiveThread()
        XCTAssertEqual(harness.appState.liveCallHeaderProfile, "default", "with no Bot Chat call, the header names the call's profile")
        XCTAssertEqual(harness.appState.classicCallHeaderProfile, "atlas", "Classic voice in the Bot Chat names the bot too")
    }

    /// A relaunched Bot Chat names its bot before the resume registers it
    /// again: the title read the saved reference's label while the composer
    /// and reply headers fell back to the workspace profile (issue 2025).
    func testARelaunchedBotChatNamesItsBotBeforeTheResumeLands() {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSession(
                    .bot(botName: "atlas", label: "Scout", sessionID: "stored-1"),
                    for: "default"
                )
            },
            lifecycleOperations: ChatResumeLifecycleOperations()
        )
        XCTAssertEqual(harness.appState.activeSessionId, "stored-1")
        harness.appState.clearBotChatRegistryForTesting()

        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertEqual(harness.appState.conversationIdentityProfile, "atlas")
        XCTAssertEqual(harness.appState.conversationAgentIdentity.name, "Scout")
    }

    /// Bot evidence can live on an ALIAS of the stored id (a compaction tip, a
    /// runtime the rebind minted, a lineage root). Healing and the
    /// missing-saved-session gate are therefore evaluated across the
    /// conversation's whole identity set, not just the stored value.
    func testStoredSelectionHealsThroughAliasAndLineageRootEvidence() async {
        var resumedProfiles: [String?] = []
        let tipRow = SessionSummary(
            id: "runtime-tip",
            storedSessionId: "stored-1",
            alternateIds: [],
            title: "Weekly digest",
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: 500,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: "canonical-root"
        )
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-1", for: "default")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [tipRow, self.makeSessionSummary(id: "ordinary-1", title: "Design review", lastActivityAt: 100)]
                },
                openSessionWithProfile: { _, id, _, profile in
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    // The canonical registry names ONLY the lineage root: the
                    // row reaches it through `lineageRootId` alone.
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "canonical-root")],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedProfiles,
            ["atlas"],
            "the alias/lineage evidence is what heals the stored selection"
        )
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.kind,
            SessionReference.Kind.bot
        )
    }

    /// A row linked to a bot only through its LINEAGE ROOT is still a bot
    /// conversation: it must not be adopted as the workspace's own, and it must
    /// not be visible on the Sessions surface.
    func testLineageRootLinkageExcludesRowFromSessionsSurfaceAndSelection() async {
        var resumedIDs: [String] = []
        let tipRow = SessionSummary(
            id: "runtime-tip",
            storedSessionId: nil,
            alternateIds: [],
            title: "Weekly digest",
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: 900,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: "canonical-root"
        )
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in
                [tipRow, self.makeSessionSummary(id: "ordinary-1", title: "Design review", lastActivityAt: 100)]
            },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "atlas", canonicalID: "canonical-root")],
                    supportsBotProtocol: false
                )
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        harness.appState.sessions = [tipRow, makeSessionSummary(id: "ordinary-1", title: "Design review")]

        XCTAssertEqual(harness.appState.activeProfileSessions.map(\.id), ["ordinary-1"])

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedIDs,
            ["ordinary-1"],
            "the newest BOT lineage tip is never the workspace's conversation"
        )
    }

    /// The rule itself recognizes the lineage-root identity (the Sessions
    /// projection and the resume selection share this one definition).
    func testOwnershipRuleRecognizesLineageRootIdentity() {
        let tipRow = SessionSummary(
            id: "runtime-tip",
            alternateIds: [],
            title: "Weekly digest",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: "canonical-root"
        )

        XCTAssertTrue(
            BotChatHygiene.isBotOwnedRow(tipRow, botOwnedSessionIDs: ["canonical-root"])
        )
        XCTAssertFalse(
            BotChatHygiene.isBotOwnedRow(tipRow, botOwnedSessionIDs: ["something-else"]),
            "unrelated evidence must not reserve an ordinary row"
        )
    }

    /// A locally-created conversation's activity is NOW: without a timestamp
    /// its row would rank behind every dated row in the "latest activity"
    /// fallback, abandoning a conversation whose first turn is still running.
    func testLocallyCreatedConversationOutranksOlderDatedRows() {
        let created = makeSessionSummary(
            id: "local-new",
            title: "New conversation",
            lastActivityAt: Date().timeIntervalSince1970
        )
        let olderDated = makeSessionSummary(id: "older", title: "Older", lastActivityAt: 100)

        XCTAssertEqual(
            ChatResumeSessionResolver.latestChat(in: [created, olderDated])?.id,
            "local-new"
        )
    }

    /// Equal instants keep the earliest catalog row — deterministic, and the
    /// behavior a `>=` refactor would silently flip.
    func testLatestChatKeepsEarliestRowOnEqualInstants() {
        let first = makeSessionSummary(id: "first", title: "First", lastActivityAt: 500)
        let second = makeSessionSummary(id: "second", title: "Second", lastActivityAt: 500)

        XCTAssertEqual(ChatResumeSessionResolver.latestChat(in: [first, second])?.id, "first")
        XCTAssertEqual(ChatResumeSessionResolver.latestChat(in: [second, first])?.id, "second")
    }

    // MARK: - connect ordering + push routing (review-gate hardening)

    /// Bot evidence must exist BEFORE the sync that decides which conversation
    /// the workspace was in: the reserved-title rule covers a cold launch, but
    /// the registry rule (and reference healing) needs the roster, so the
    /// roster load leads the connect sequence. (With bots on hand, kept from
    /// the dashboard's last read, the saved chat may go out beside it:
    /// AppStateChatResumeTests' testSavedChatResumesBeforeTheConnectionsBotsLand.)
    func testConnectLoadsBotRosterBeforeTheResumeDecision() async {
        var events: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            connectClient: { _ in },
            loadCatalog: { _, _ in
                events.append("catalog")
                return [self.makeSessionSummary(id: "ordinary-1", title: "Design review")]
            },
            mintTicket: { _ in "refreshed-ticket" },
            openSessionWithProfile: { _, id, _, _ in
                events.append("resume:\(id)")
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            loadProfiles: {},
            loadBusyInputMode: { _ in },
            loadProfileDisplayPreferences: {},
            loadSlashCommands: {},
            loadBotRoster: {
                events.append("roster")
            }
        ))

        await harness.appState.connect(
            with: HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        )

        XCTAssertEqual(events.first, "roster", "the roster load leads the sequence: \(events)")
        XCTAssertLessThan(
            events.firstIndex(of: "roster") ?? .max,
            events.firstIndex(of: "catalog") ?? .max,
            "bot evidence is in hand before the resume decision: \(events)"
        )
    }

    /// A decision pushed from a Bot Chat names the BOT's profile. Adopting it
    /// as this dashboard's workspace would turn a bot conversation into the
    /// workspace's own context, so the decision opens in that Bot Chat
    /// instead, with the workspace left as it is.
    func testDecisionFromBotChatOpensItsBotChatInsteadOfSwitchingWorkspace() async {
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "atlas", canonicalID: "stored-1")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        // The roster the guard reads; the connect sequence loads the same one
        // before any resume decision runs.
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "stored-1",
                type: "approval"
            )
        )

        XCTAssertTrue(routed, "a Bot Chat decision opens that Bot Chat, where it is answered")
        XCTAssertEqual(harness.appState.activeProfile, "default", "the workspace profile is untouched")
        XCTAssertEqual(resumedIDs, ["runtime-1"], "the open addresses the Bot Chat's lineage tip")
        XCTAssertEqual(resumeProfiles, ["atlas"], "and rides the bot's own profile")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// A relay clarify pushed from a Bot Chat exists only on the push: its
    /// card is recorded for the bot's chat and is answerable once it opens.
    func testClarifyPushedFromBotChatRendersInItsBotChat() async {
        let cacheSuite = "BotModeTests.clarify-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeBotHarness(
            sessionPresentationCache: cache,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-1")],
                        supportsBotProtocol: false
                    )
                },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "stored-1",
                type: "input.needed",
                decision: .clarify(
                    requestId: "conduit-push-bot1",
                    question: "Which color?",
                    choices: ["Red", "Blue"]
                )
            )
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        let card = harness.appState.messages.first { $0.role == .clarify }
        XCTAssertEqual(card?.clarify?.requestId, "conduit-push-bot1")
        XCTAssertEqual(card?.clarify?.status, .pending)
    }

    /// The reported duplicate (Raiden, 2026-11-04): the Bot Chat opened from
    /// the notification already holds Hermes' own card for the question, so
    /// the notification's copy is not added beside it.
    func testClarifyPushedFromBotChatDoesNotDoubleHermesCard() async {
        await assertClarifyPushFromBotChat(hermesCardStatus: .pending, restoresCopy: false)
    }

    /// Hermes' card with a failed answer still holds the question (it can
    /// be retried), so the tapped push's copy stays out too.
    func testClarifyPushedFromBotChatDoesNotDoubleAnErroredHermesCard() async {
        await assertClarifyPushFromBotChat(hermesCardStatus: .error, restoresCopy: false)
    }

    /// An older answered card that asked the same thing doesn't hold the
    /// question asked again: the tapped push restores its card (issue 2556).
    func testClarifyPushedFromBotChatRestoresPastAnAnsweredHermesCard() async {
        await assertClarifyPushFromBotChat(hermesCardStatus: .answered, restoresCopy: true)
    }

    private func assertClarifyPushFromBotChat(
        hermesCardStatus: ClarifyQuestion.Status,
        restoresCopy: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let cacheSuite = "BotModeTests.clarify-double-\(UUID().uuidString)"
        guard let cacheDefaults = UserDefaults(suiteName: cacheSuite) else {
            XCTFail("Could not create isolated UserDefaults suite", file: file, line: line)
            return
        }
        let cache = SessionPresentationCache(defaults: cacheDefaults)
        defer {
            cache.clear()
            cacheDefaults.removePersistentDomain(forName: cacheSuite)
        }
        let harness = makeBotHarness(
            sessionPresentationCache: cache,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(
                        sessionId: id,
                        storedSessionId: "stored-1",
                        messages: [
                            ChatMessage(
                                id: "clarify-gateway-rid-1",
                                role: .clarify,
                                content: "Which color?",
                                timestamp: "1",
                                clarify: ClarifyActivity(
                                    requestId: "gateway-rid-1",
                                    questions: [ClarifyQuestion(
                                        id: "q0",
                                        question: "Which color?",
                                        choices: [ClarifyChoice(label: "Red", value: "Red"),
                                                  ClarifyChoice(label: "Blue", value: "Blue")],
                                        status: hermesCardStatus,
                                        answer: hermesCardStatus == .answered ? "Red" : nil
                                    )]
                                )
                            )
                        ],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-1")],
                        supportsBotProtocol: false
                    )
                },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
                }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "stored-1",
                type: "input.needed",
                decision: .clarify(
                    requestId: "conduit-push-bot1",
                    question: "Which color?",
                    choices: ["Red", "Blue"]
                )
            )
        )

        XCTAssertTrue(routed, file: file, line: line)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas", file: file, line: line)
        let cards = harness.appState.messages.filter { $0.role == .clarify }
        XCTAssertEqual(
            Set(cards.compactMap { $0.clarify?.requestId }),
            restoresCopy ? ["gateway-rid-1", "conduit-push-bot1"] : ["gateway-rid-1"],
            file: file, line: line
        )
        XCTAssertEqual(cards.count, restoresCopy ? 2 : 1, file: file, line: line)
        let cached = cache.merge(
            [],
            profile: "atlas",
            sessionIDs: ["stored-1", "runtime-1"],
            includePendingClarifications: true
        )
        XCTAssertEqual(
            cached.contains { $0.clarify?.requestId == "conduit-push-bot1" },
            restoresCopy,
            "The copy is kept for a later open only when it was drawn",
            file: file, line: line
        )
    }

    /// The plain reply push from a Bot Chat (#650): tapping it opens that
    /// bot's chat in Bots, not the workspace chat that was open before.
    func testReplyFromBotChatOpensItsBotChat() async {
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-scout",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [
                        self.makeBot(name: "atlas", canonicalID: "stored-atlas"),
                        self.makeBot(name: "scout", canonicalID: "stored-scout")
                    ],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, profile in
                [BotChatLookupRow(id: "stored-\(profile)", resolvedID: "runtime-\(profile)", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "scout", sessionId: "stored-scout", type: "response.ready")
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(harness.appState.activeProfile, "default", "the workspace profile is untouched")
        XCTAssertEqual(resumedIDs, ["runtime-scout"], "the replying bot's chat opens, no other")
        XCTAssertEqual(resumeProfiles, ["scout"])
        XCTAssertEqual(harness.appState.activeBotChatProfile, "scout")
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// A reply whose profile names the owning bot only with case folded may
    /// come from a different profile on a case-sensitive host, so it is not
    /// opened as that bot's chat. A call keeps opening by the chat's ids.
    func testBotChatPushFromCaseOnlyProfileMatchIsNotOpened() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-atlas", resolvedID: "atlas-tip", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "atlas", sessionId: "stored-atlas", type: "response.ready")
        )

        XCTAssertFalse(routed)
        XCTAssertTrue(resumedIDs.isEmpty)
        XCTAssertEqual(harness.appState.activeProfile, "default")
        XCTAssertEqual(
            harness.appState.errorMessage,
            "Could not tell this notification's workspace apart from a Bot Chat. Open Bots or the workspace list to continue."
        )

        // A call from the same chat still opens by the chat's ids, as before.
        harness.appState.errorMessage = nil
        let call = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "stored-atlas",
                type: HermesCallRequest.type,
                call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["stored-atlas"])
            )
        )
        XCTAssertTrue(call)
        XCTAssertEqual(resumedIDs, ["atlas-tip"])
        XCTAssertEqual(harness.appState.activeProfile, "default")
    }

    // MARK: - calls from a Bot Chat

    /// A call from Hermes placed in a Bot Chat opens that Bot Chat, as Bots
    /// does: the answered call opens voice there, so the chat has to be on
    /// screen. The workspace profile stays.
    func testCallFromBotChatOpensItsBotChatWithoutSwitchingWorkspace() async {
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "atlas", canonicalID: "stored-1")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "stored-1",
                type: HermesCallRequest.type,
                call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["stored-1"])
            )
        )

        XCTAssertTrue(routed, "the call's Bot Chat opens so its voice can start there")
        XCTAssertEqual(harness.appState.activeProfile, "default", "the workspace profile is untouched")
        XCTAssertEqual(resumedIDs, ["runtime-1"], "the open addresses the Bot Chat's lineage tip")
        XCTAssertEqual(resumeProfiles, ["atlas"], "and rides the bot's own profile")
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-1")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "atlas")
        XCTAssertNil(harness.appState.errorMessage)
    }

    /// A Bot Chat this process opened is known by its runtime id before the
    /// roster names it: a call pushed under that id finds its bot through
    /// the registry.
    func testCallFromRegisteredBotChatOpensThroughTheRegistry() async {
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, profile in
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [self.makeBot(name: "atlas")], supportsBotProtocol: false)
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-9", resolvedID: "runtime-9", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        harness.appState.noteBotChatSessionForTesting("runtime-9", profile: "atlas")

        // No profile on the push: only the registry can name the bot.
        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: nil,
                sessionId: "runtime-9",
                type: HermesCallRequest.type,
                call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["runtime-9"])
            )
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(resumeProfiles, ["atlas"])
        XCTAssertEqual(harness.appState.activeSessionId, "runtime-9")
        XCTAssertEqual(harness.appState.activeProfile, "default")
    }

    /// A call from a Bot Chat whose bot the roster doesn't list can't open
    /// it the way Bots does, so it is refused as before; nothing guesses.
    func testCallFromBotChatOfUnlistedBotIsRefused() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [self.makeBot(name: "atlas")], supportsBotProtocol: false)
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        harness.appState.noteBotChatSessionForTesting("runtime-9", profile: "ghost")

        // The push names a listed bot's profile, but the chat is ghost's:
        // that profile stamp never picks another bot's chat.
        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "atlas",
                sessionId: "runtime-9",
                type: HermesCallRequest.type,
                call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["runtime-9"])
            )
        )

        XCTAssertFalse(routed)
        XCTAssertTrue(resumedIDs.isEmpty)
        XCTAssertEqual(harness.appState.activeProfile, "default")
        XCTAssertEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it."
        )
    }

    /// An ordinary chat that only carries the reserved "Bot Chat" title is
    /// no bot's chat: a call from it is not opened in Bots, even when its
    /// profile is on the roster.
    func testCallFromChatWithOnlyTheReservedTitleIsNotOpenedInBots() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-x", title: "Bot Chat")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "default", canonicalID: "stored-default")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in [] }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(
                profile: "default",
                sessionId: "ordinary-x",
                type: HermesCallRequest.type,
                call: HermesCallRequest(id: "call-1", kind: .done, title: nil, sessionIDs: ["ordinary-x"])
            )
        )

        XCTAssertFalse(routed)
        XCTAssertNotEqual(harness.appState.activeSessionId, "stored-default", "no bot's chat is opened")
        XCTAssertEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it."
        )
    }

    // MARK: - review round 3: scope case + ownership evidence

    /// A Hermes profile name is a wire identity, NOT a dictionary key: the
    /// gateway keys its per-profile store by the EXACT spelling, and the
    /// dashboard paths pass `activeProfile` verbatim. A mixed-case bot profile
    /// must therefore survive persistence and come back verbatim — a
    /// case-folded scope restores the conversation against a profile the
    /// gateway does not have.
    func testMixedCaseBotProfileScopeSurvivesRelaunchVerbatim() async {
        let suite = "BotModeTests.ScopeCase.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Failed to create test UserDefaults suite")
        }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let operations = ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-1",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        )
        let bot = makeBot(name: "Atlas", canonicalID: "stored-1")

        // First launch: the user opens the bot's chat.
        let first = makeBotHarness(reusing: defaults, lifecycleOperations: operations)
        first.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let openedOnFirstLaunch = await first.appState.openBotChat(for: bot)
        XCTAssertTrue(openedOnFirstLaunch)
        XCTAssertEqual(
            first.store.lastSession(for: "default")?.scopeProfile,
            "Atlas",
            "the persisted scope keeps the profile's canonical spelling"
        )

        // Relaunch: a fresh process over the same defaults.
        var resumedProfiles: [String?] = []
        let relaunched = makeBotHarness(
            reusing: defaults,
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, profile in
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in }
            )
        )
        relaunched.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        relaunched.appState.clearBotChatRegistryForTesting()

        await relaunched.appState.syncSession(
            purpose: .preserveCurrent,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedProfiles,
            ["Atlas"],
            "the resume addresses the profile by its canonical name, never a case-folded one"
        )
        XCTAssertEqual(
            relaunched.store.lastSession(for: "default")?.resumeProfileScope,
            "Atlas"
        )
    }

    /// A Bot Chat opened in THIS process is bot evidence even when the roster
    /// never loaded: the runtime registry names the profile its RPCs ride.
    func testProfileOwnershipRecognizesRuntimeRegistryWithoutRoster() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-1",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let openedTheBotChat = await harness.appState.openBotChat(for: makeBot(name: "Atlas"))
        XCTAssertTrue(openedTheBotChat)
        XCTAssertTrue(harness.appState.botRoster.isEmpty, "no roster was ever loaded")

        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .botOwned,
            "the registry's exact-cased bot profile is recognized"
        )
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("atlas"),
            .botOwned,
            "and case-insensitively, so a differently-cased push cannot slip past"
        )
    }

    /// Without a usable roster, absence of bot evidence proves nothing: the
    /// verdict must be `unverifiable`, never a default "ordinary".
    func testProfileOwnershipIsUnverifiableWithoutUsableRosterEvidence() async {
        var rosterLoaded = false
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            botRoster: { _ in
                rosterLoaded = true
                throw RpcError(code: 5000, message: "state.db is locked")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertTrue(rosterLoaded)
        XCTAssertTrue(harness.appState.botRoster.isEmpty)

        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .unverifiable,
            "a failed probe must not read as 'not a bot'"
        )

        // A successfully loaded roster IS usable evidence: absence now means
        // this profile is an ordinary workspace.
        let known = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [self.makeBot(name: "Atlas", canonicalID: "stored-1")], supportsBotProtocol: false)
            }
        ))
        known.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await known.appState.refreshBotRoster()

        XCTAssertEqual(known.appState.profileOwnershipVerdictForTesting("analyst"), .ordinary)
        XCTAssertEqual(known.appState.profileOwnershipVerdictForTesting("Atlas"), .botOwned)
    }

    /// The push path itself: a bot-owned target fails closed with the Bot Chat
    /// message; a target whose ownership cannot be established fails closed
    /// too (adopting it could hand a bot conversation the workspace's context);
    /// and a verifiably ordinary workspace still proceeds to switch.
    func testNotificationRoutingFailsClosedWithoutOwnershipEvidence() async {
        var resumedIDs: [String] = []
        let unresolved = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                throw RpcError(code: 5000, message: "state.db is locked")
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        unresolved.appState.client = HermesClient(connection: connection, profile: "default")
        unresolved.appState.connection = connection
        await unresolved.appState.refreshBotRoster()

        let refused = await unresolved.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "analyst", sessionId: "stored-1", type: "approval")
        )

        XCTAssertFalse(refused, "an unverifiable workspace is not adopted")
        XCTAssertEqual(unresolved.appState.activeProfile, "default")
        XCTAssertTrue(resumedIDs.isEmpty)
        XCTAssertEqual(
            unresolved.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again."
        )

        // Verifiably ordinary: the guard lets the switch attempt through, so
        // the failure (if any) is not the Bot Mode refusal.
        let ordinaryTarget = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")], supportsBotProtocol: false)
            },
            findBotChat: { _, _ in [] }
        ))
        ordinaryTarget.appState.client = HermesClient(connection: connection, profile: "default")
        ordinaryTarget.appState.connection = connection
        await ordinaryTarget.appState.refreshBotRoster()

        XCTAssertEqual(
            ordinaryTarget.appState.profileOwnershipVerdictForTesting("analyst"),
            .ordinary
        )
        _ = await ordinaryTarget.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "analyst", sessionId: "stored-1", type: "approval")
        )
        XCTAssertNotEqual(
            ordinaryTarget.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it.",
            "an ordinary workspace is not refused as Bot Mode"
        )
        XCTAssertNotEqual(
            ordinaryTarget.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again.",
            "and it is not refused for missing evidence either"
        )
    }

    /// #789: a roster or canonical lookup that failed leaves the workspace
    /// unverified, not refused: nothing is adopted, the route retries, and
    /// the error waits for its window to run out instead of showing while
    /// a retry may still pass. The no-retry open says it at once.
    func testUnverifiableWorkspaceIsRetriedNotRefused() async {
        var rosterFails = true
        var lookupFails = false
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                if rosterFails { throw RpcError(code: 5000, message: "state.db is locked") }
                return BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                if lookupFails { throw RpcError(code: 5000, message: "state.db is locked") }
                return []
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        let target = ConduitNotificationTarget(profile: "analyst", sessionId: "stored-1", type: "approval")
        let unverified = AppState.NotificationOpenOutcome.unverified(
            "Could not verify that workspace for this notification. Reconnect and try again."
        )

        let rosterOutcome = await harness.appState.openNotificationTargetOutcome(target)
        XCTAssertEqual(rosterOutcome, unverified)
        XCTAssertNil(harness.appState.errorMessage, "a retry may still pass")
        XCTAssertEqual(harness.appState.activeProfile, "default")
        XCTAssertTrue(resumedIDs.isEmpty)

        rosterFails = false
        lookupFails = true
        let lookupOutcome = await harness.appState.openNotificationTargetOutcome(target)
        XCTAssertEqual(lookupOutcome, unverified)
        XCTAssertNil(harness.appState.errorMessage)
        XCTAssertEqual(harness.appState.activeProfile, "default")
        XCTAssertTrue(resumedIDs.isEmpty)

        let opened = await harness.appState.openNotificationTarget(target)
        XCTAssertFalse(opened)
        XCTAssertEqual(
            harness.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again."
        )
    }

    /// A gateway that cannot list profiles has no Bot Mode at all — the probe
    /// IS `profiles.list` — so no profile on it can be a bot's. Refusing every
    /// cross-profile route there would break working routing to protect against
    /// bots that cannot exist.
    func testProfileOwnershipTreatsUnsupportedGatewayAsOrdinary() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            botRoster: { _ in
                throw RpcError(code: -32601, message: "unknown method: profiles.list")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()

        XCTAssertEqual(harness.appState.botModePhase, .gatewayUnsupported)
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .ordinary,
            "a gateway without Bot Mode cannot host bot profiles"
        )
    }

    /// The ownership evidence is cached for the render/event paths, so a
    /// registry mutation must be reflected immediately: a stale cache would
    /// read a just-opened Bot Chat's profile as an ordinary workspace and let
    /// the push guard fail open.
    func testOwnershipEvidenceCacheIsInvalidatedByRegistryMutation() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-1",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // Prime the cache with no evidence at all…
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .unverifiable
        )

        // …then open a bot chat, which registers the profile its RPCs ride.
        let opened = await harness.appState.openBotChat(for: makeBot(name: "Atlas"))
        XCTAssertTrue(opened)

        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .botOwned,
            "the freshly registered scope is visible without a roster"
        )

        // And clearing the registry is reflected too.
        harness.appState.clearBotChatRegistryForTesting()
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .unverifiable
        )
    }

    /// A roster retained across a FAILED refresh is stale in the one direction
    /// that matters: a bot registered since the last success is missing from it,
    /// so absence stops being evidence. The verdict must go back to
    /// `unverifiable` rather than reading that bot's profile as an ordinary
    /// workspace.
    func testStaleRosterAfterFailedRefreshIsNotAbsenceEvidence() async {
        var shouldFail = false
        let bot = makeBot(name: "Atlas", canonicalID: "stored-atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            refreshContext: { _, _ in },
            botRoster: { _ in
                if shouldFail {
                    throw RpcError(code: 5000, message: "state.db is locked")
                }
                return BotRosterSnapshot(bots: [bot], supportsBotProtocol: false)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .ordinary,
            "a verified roster makes absence meaningful"
        )

        // The next refresh fails; the roster stays on screen (stale).
        shouldFail = true
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botRoster.map(\.name), ["Atlas"], "the roster is retained")
        guard case .failed = harness.appState.botModePhase else {
            return XCTFail("expected a failed refresh phase, got \(harness.appState.botModePhase)")
        }

        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .unverifiable,
            "a bot added since the last successful refresh could be missing from the stale roster"
        )
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .botOwned,
            "positive evidence from the retained roster still counts"
        )
    }

    /// A mixed-case bot profile whose canonical row is stamped with a
    /// differently-cased owner is still that bot's canonical chat: the row
    /// hygiene check compares like `ownsProfile` does, not case-sensitively.
    func testCanonicalRowOwnerMatchingIsCaseInsensitive() {
        let bot = makeBot(name: "Atlas", canonicalID: "stored-atlas")
        let row = makeSessionSummary(
            id: "runtime-row",
            title: BotMode.canonicalChatTitle,
            storedID: nil,
            profile: "atlas"
        )

        XCTAssertTrue(BotChatHygiene.isCanonicalBotChatRow(row, roster: [bot]))
        XCTAssertTrue(
            BotChatHygiene.ordinaryResumeCandidates([row], roster: [bot]).isEmpty,
            "and it is therefore never an ordinary resume candidate"
        )
    }

    /// A roster loaded at connect is not evidence about what the gateway knows
    /// NOW: a bot registered since then is missing from it, and its profile
    /// would read as an ordinary workspace. The routing decision therefore
    /// refreshes the roster itself, so the absence it reads is current.
    func testRoutingRefreshesRosterBeforeTrustingAbsence() async {
        var botRegistered = false
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumedProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: botRegistered ? [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")] : [],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-atlas", resolvedID: "atlas-tip", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection

        // Connect-time load: the gateway knows no bots yet.
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertTrue(harness.appState.botRoster.isEmpty)

        // The bot is registered on the gateway, with no client-side refresh.
        botRegistered = true

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "stored-atlas", type: "approval")
        )

        XCTAssertTrue(routed, "the profile became a bot's between the load and the decision")
        XCTAssertEqual(harness.appState.activeProfile, "default", "so its chat opens in Bots, not as a workspace")
        XCTAssertEqual(resumedIDs, ["atlas-tip"])
        XCTAssertEqual(resumedProfiles, ["Atlas"])
        XCTAssertEqual(harness.appState.activeBotChatProfile, "Atlas")
    }

    /// The decision-time refresh must not break the ordinary case: a target that
    /// is still absent from the refreshed roster is a workspace.
    func testRoutingStillProceedsForWorkspaceAbsentFromFreshRoster() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in [] }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection

        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "analyst", sessionId: "stored-1", type: "approval")
        )

        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it.",
            "an ordinary workspace is never refused as Bot Mode"
        )
        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again.",
            "and the fresh roster is usable evidence, not unverifiable"
        )
    }

    /// A bot's workstream in another profile opens without asking the roster
    /// or that profile for its Bot Chat first: its bot's work says what it
    /// is, and each question held the open up (Eric 2026-12-25). Any other
    /// chat there is still asked about.
    func testAKnownWorkstreamInAnotherProfileOpensWithoutTheBotChatChecks() async throws {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        addTeardownBlock { KeychainHelper.useBackendForTesting(KeychainHelper.SystemKeychainBackend()) }
        var steps: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            connectClient: { _ in steps.append("switch") },
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            mintTicket: { _ in
                steps.append("switch")
                return "profile-ticket"
            },
            openSessionWithProfile: { _, id, _, _ in
                steps.append("resume \(id)")
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            pendingApprovals: { _, _ in [] },
            loadProfiles: {},
            loadBusyInputMode: { _ in },
            loadProfileDisplayPreferences: {},
            loadSlashCommands: {},
            botRoster: { _ in
                steps.append("roster")
                return BotRosterSnapshot(bots: [self.makeBot(name: "atlas")], supportsBotProtocol: false)
            },
            findBotChat: { _, profile in
                steps.append("bot chat of \(profile)")
                throw HermesError.invalidResponse
            }
        ))
        let appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        appState.client = HermesClient(connection: connection, profile: "default")
        appState.connection = connection
        appState.showLogin = false
        appState.profiles = ["default", "atlas"]
        addTeardownBlock { appState.client?.disconnect() }
        await appState.refreshBotRoster()
        appState.botWork.set(try XCTUnwrap(BotWorkSnapshot(
            response: ["ok": true, "policy": "open", "work": [
                ["ref": "W1", "kind": "workstream", "status": "running", "title": "Login bug", "session_id": "work-1"]
            ]],
            profile: "atlas"
        )))

        steps = []
        let other = await appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "atlas", sessionId: "other-1", type: nil, isChatLink: true)
        )
        XCTAssertFalse(other, "Its check failed, and nothing else says what it is")
        XCTAssertEqual(steps, ["roster", "bot chat of atlas"])
        XCTAssertEqual(appState.activeProfile, "default")

        steps = []
        let opened = await appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "atlas", sessionId: "work-1", type: nil, isChatLink: true)
        )
        XCTAssertTrue(opened)
        XCTAssertEqual(appState.activeSessionId, "work-1")
        XCTAssertEqual(steps.first, "switch", "\(steps)")
        XCTAssertFalse(steps.contains("bot chat of atlas"), "\(steps)")
        XCTAssertTrue(steps.contains("resume work-1"), "\(steps)")
        XCTAssertEqual(appState.activeProfile, "atlas")
    }

    /// `profiles.list` lists EVERY Hermes profile, the default and the active
    /// workspace included, and the notifier stamps its profile on every push.
    /// A reply (or a background turn) in an ordinary conversation of the
    /// workspace on screen must still open: only the conversation being a
    /// bot's canonical chat makes a push a Bot Chat decision.
    func testPushForWorkspaceConversationOpensWhenItsProfileIsOnTheRoster() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSession: { _, id, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [
                        self.makeBot(name: "default", canonicalID: "default-bot-chat"),
                        self.makeBot(name: "Atlas", canonicalID: "stored-atlas")
                    ],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "default-bot-chat", title: BotMode.canonicalChatTitle)]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.activeProfile, "default")

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "ordinary-1", type: "response")
        )

        XCTAssertTrue(routed, "a workspace conversation opens even though its profile is on the roster")
        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it."
        )
        XCTAssertEqual(resumedIDs, ["ordinary-1"])
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-1")

        // The same profile's canonical Bot Chat opens as that bot's chat.
        let botChat = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "default-bot-chat", type: "approval")
        )
        XCTAssertTrue(botChat)
        XCTAssertEqual(resumedIDs, ["ordinary-1", "default-bot-chat"])
        XCTAssertEqual(harness.appState.activeBotChatProfile, "default")
    }

    /// A push's chat the session authority didn't find is tried again with the
    /// route's other passing failures; one Hermes refused for good isn't.
    func testAPushForAChatNotFoundForAMomentIsTriedAgain() async {
        let delay = AppState.resumeAskAgainDelay
        AppState.resumeAskAgainDelay = .zero
        defer { AppState.resumeAskAgainDelay = delay }
        var refusal = RpcError(code: 4001, message: "not_found", reason: "not_found", method: "session.resume")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, _, _, _ in throw refusal },
            refreshContext: { _, _ in },
            botRoster: { _ in BotRosterSnapshot(bots: [], supportsBotProtocol: false) },
            findBotChat: { _, _ in [] }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        let target = ConduitNotificationTarget(profile: "default", sessionId: "ordinary-1", type: "response")

        let passing = await harness.appState.openNotificationTargetOutcome(target)
        XCTAssertEqual(passing, .retry)
        XCTAssertEqual(harness.appState.notificationRouteFailure?.target, target, "its words wait for the retries' end")

        refusal = RpcError(code: 4007, message: "session not found")
        let refused = await harness.appState.openNotificationTargetOutcome(target)
        XCTAssertEqual(refused, .failed)
        XCTAssertNil(harness.appState.notificationRouteFailure)
    }

    /// Crossing into another profile that is on the roster is still a workspace
    /// switch when the conversation is not that profile's Bot Chat.
    func testPushForOtherWorkspaceIsNotRefusedBecauseItsProfileIsOnTheRoster() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in [] }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "atlas-workspace-1", type: "response")
        )

        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it.",
            "an ordinary conversation of a rostered profile is not a Bot Chat"
        )
        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again."
        )
    }

    /// A push for the profile on screen whose chat the list on hand shows
    /// as an ordinary chat opens without asking the profile for its Bot
    /// Chat: that lookup only finds a compacted Bot Chat's tip, which the
    /// list hides, and it held every tap a round trip first. A chat the
    /// list doesn't show still asks.
    func testASameProfilePushListedAsAnOrdinaryChatSkipsTheBotChatLookup() async {
        var lookups = 0
        var resumedIDs: [String] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review", storedID: "ordinary-1")] },
            openSessionWithProfile: { _, id, _, _ in
                resumedIDs.append(id)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                lookups += 1
                return []
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        harness.appState.sessions = [
            self.makeSessionSummary(id: "ordinary-1", title: "Design review", storedID: "ordinary-1"),
            self.makeSessionSummary(id: "ordinary-2", title: "Budget")
        ]

        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "ordinary-1", type: "response.ready")
        )
        XCTAssertTrue(opened)
        XCTAssertEqual(resumedIDs, ["ordinary-1"])
        XCTAssertEqual(lookups, 0, "the list on hand already says it's an ordinary chat")

        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "unlisted-1", type: "response.ready")
        )
        XCTAssertEqual(lookups, 1, "a chat the list doesn't show is looked up")

        // A push naming a stored chat its listed row doesn't list: the
        // route opens that stored chat, which the row doesn't vouch for.
        // (The last open's list read left only the catalog's row.)
        harness.appState.sessions = [self.makeSessionSummary(id: "ordinary-2", title: "Budget")]
        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "ordinary-2", durableSessionID: "stored-elsewhere",
                                      type: "response.ready")
        )
        XCTAssertEqual(lookups, 2, "a row without the push's stored id doesn't vouch for it")

        // A runtime id alone, listed on a row stored under another id: one
        // Hermes may have reused, so the row doesn't vouch for it either.
        harness.appState.sessions = [self.makeSessionSummary(id: "ordinary-3", title: "Notes", storedID: "stored-notes")]
        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "ordinary-3", type: "response.ready")
        )
        XCTAssertEqual(lookups, 3, "a runtime id alone needs a row stored under it")
    }

    /// The same compaction gap on the profile already on screen: the Bot
    /// Chat's tip is hidden from the session catalog, so only the canonical
    /// lookup can name it, and the push opens that Bot Chat in Bots instead
    /// of a workspace row.
    func testSameProfilePushForCompactedBotChatOpensInBots() async {
        var resumedIDs: [String] = []
        var resumeProfiles: [String?] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, profile in
                resumedIDs.append(id)
                resumeProfiles.append(profile)
                return SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "default", canonicalID: "default-bot-chat")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(
                    id: "default-bot-chat",
                    resolvedID: "default-tip",
                    title: BotMode.canonicalChatTitle
                )]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "default", sessionId: "default-tip", type: "response")
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(resumedIDs, ["default-tip"], "the Bot Chat's tip opens, not a workspace row")
        XCTAssertEqual(resumeProfiles, ["default"], "under the bot's own profile")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "default")
    }

    /// The chats a client knew were a bot's go with it to the next client on
    /// the same dashboard, through a reconnect (connect(with:), as a silent
    /// re-auth makes) and a profile switch; another dashboard's client
    /// starts without them (issue 2277).
    func testAReconnectAndAProfileSwitchKeepTheBotChatProfileMap() async {
        var connected: [HermesClient] = []
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            connectClient: { client in connected.append(client) },
            loadCatalog: { _, _ in [] },
            mintTicket: { _ in "ticket-2" },
            openSession: { _, id, _ in
                SessionResumeResult(sessionId: id, messages: [], snapshot: SessionRuntimeSnapshot(object: [:]))
            },
            refreshContext: { _, _ in }
        ))
        let appState = harness.appState
        let connection = HermesConnection(baseUrl: "https://127.0.0.1:1", ticket: "saved")
        let first = HermesClient(connection: connection, profile: "default")
        first.noteSessionProfile("atlas", for: ["bot-chat-1"])
        appState.connection = connection
        appState.client = first
        appState.isConnected = true

        await appState.connect(with: connection, profile: "default")
        XCTAssertEqual(connected.last?.sessionProfile(for: "bot-chat-1"), "atlas", "a reconnect keeps it")
        await appState.switchProfile(to: "work")
        XCTAssertEqual(appState.client?.sessionProfile(for: "bot-chat-1"), "atlas", "so does a profile switch")
        await appState.connect(with: HermesConnection(baseUrl: "https://127.0.0.2:1", ticket: "other"), profile: "default")
        XCTAssertNil(connected.last?.sessionProfile(for: "bot-chat-1"), "another dashboard's client starts without it")
    }

    /// A Bot Chat open a newer chat open overtook neither holds its failure
    /// for the route's end nor puts back the line: the screen is the newer
    /// open's (issue 2324), and the route isn't tried again (issue 3587).
    func testASupersededBotChatOpenHoldsNoRouteFailure() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [] },
            openSessionWithProfile: { _, _, _, _ in throw URLError(.timedOut) },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "default", canonicalID: "default-bot-chat")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "default-bot-chat", resolvedID: "default-tip", title: BotMode.canonicalChatTitle)]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()
        let appState = harness.appState
        let attempt = UUID()
        appState.activeNotificationOpenAttemptID = attempt
        let generation = appState.beginExplicitChatViewportTransition()
        // A chat the user opened meanwhile: the open is superseded whether
        // it fails before or at its session open.
        appState.beginExplicitChatViewportTransition()
        let outcome = await appState.routeBotOwnedNotification(
            ConduitNotificationTarget(profile: "default", sessionId: "default-tip", type: "response"),
            notifiedProfile: "default",
            canonicalProfile: "default",
            attemptID: attempt,
            transitionGeneration: generation
        )
        XCTAssertFalse(appState.botRoster.isEmpty, "the roster names the bot")
        XCTAssertEqual(outcome, .superseded, "it stands down rather than take the screen back on a retry (issue 3587)")
        XCTAssertNil(appState.notificationRouteFailure, "a superseded open holds nothing")
    }

    /// A Bot Chat that compacted after the roster was read is known to the
    /// roster only by its old canonical id. The target profile's canonical
    /// lookup reports the lineage tip, so the push opens the Bot Chat in Bots
    /// BEFORE the dashboard could adopt the bot's profile; a failed lookup
    /// fails closed.
    func testCrossProfilePushForCompactedBotChatOpensInBotsBeforeTheSwitch() async {
        var lookupFails = false
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                if lookupFails { throw RpcError(code: 5000, message: "state.db is locked") }
                return [BotChatLookupRow(
                    id: "stored-atlas",
                    resolvedID: "atlas-tip",
                    title: BotMode.canonicalChatTitle
                )]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        await harness.appState.refreshBotRoster()

        let botChat = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "atlas-tip", type: "response")
        )
        XCTAssertTrue(botChat)
        XCTAssertEqual(harness.appState.activeBotChatProfile, "Atlas")
        XCTAssertEqual(harness.appState.activeProfile, "default", "the bot's profile was never adopted")

        lookupFails = true
        let unverified = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "atlas-other", type: "response")
        )
        XCTAssertFalse(unverified)
        XCTAssertEqual(
            harness.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again."
        )
        XCTAssertEqual(harness.appState.activeProfile, "default")
    }

    /// A padded id must resolve in the registry wherever it is looked up: the
    /// keys are normalized on write, so the scope fast path and the identity
    /// guard have to normalize their queries too, or a Bot Chat reads as an
    /// ordinary conversation in one of them.
    func testPaddedSessionIDStillResolvesAsBotConversation() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            openSessionWithProfile: { _, _, _, _ in
                SessionResumeResult(
                    sessionId: "runtime-1",
                    storedSessionId: "stored-1",
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-1", resolvedID: "runtime-1", title: "Bot Chat")]
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        let opened = await harness.appState.openBotChat(for: makeBot(name: "atlas"))
        XCTAssertTrue(opened)

        XCTAssertEqual(harness.appState.botConversationProfileForTesting("runtime-1"), "atlas")
        XCTAssertEqual(
            harness.appState.botConversationProfileForTesting("  runtime-1  "),
            "atlas",
            "the padded spelling resolves through the same normalization the keys use"
        )
        XCTAssertNil(harness.appState.botConversationProfileForTesting("   "))
    }

    /// Refusal folds case, so a name that differs only in casing may be an
    /// unrelated workspace: the user is told that instead of being told the
    /// decision belongs to a Bot Chat.
    func testCaseInsensitiveOnlyMatchReportsItsOwnReason() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            },
            findBotChat: { _, _ in
                [BotChatLookupRow(id: "stored-atlas", resolvedID: "atlas-tip", title: "Bot Chat")]
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection

        // Exactly the bot's spelling: its Bot Chat opens.
        let opened = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "stored-atlas", type: "approval")
        )
        XCTAssertTrue(opened)
        XCTAssertNil(harness.appState.errorMessage)

        // A different spelling that only matches with case folded: its own reason.
        _ = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "atlas", sessionId: "stored-atlas", type: "approval")
        )
        XCTAssertEqual(
            harness.appState.errorMessage,
            "Could not tell this notification's workspace apart from a Bot Chat. Open Bots or the workspace list to continue."
        )
    }

    /// An UNTYPED (pre-v2) reference cannot authorise the catalog-absent escape
    /// hatch while bot evidence is unreadable: the id might name a bot chat a
    /// build without kinds wrote there, and resuming it as this workspace's
    /// conversation is the fail-open this PR closes. Our own typed writes keep
    /// the escape hatch.
    func testUntypedReferenceDeclinesTheCatalogAbsentEscapeHatchWithoutEvidence() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                // A v1 payload: a bare id, migrated as an untyped reference.
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-ambiguous"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    throw RpcError(code: 5000, message: "state.db is locked")
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        XCTAssertTrue(harness.store.lastSession(for: "default")?.isUnverified ?? false)

        // Bot evidence is unreadable (the probe failed), so the ambiguous id is
        // not resumed; the workspace falls back to its newest conversation.
        await harness.appState.refreshBotRoster()
        guard case .failed = harness.appState.botModePhase else {
            return XCTFail("expected a failed probe, got \(harness.appState.botModePhase)")
        }
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertFalse(
            resumedIDs.contains("stored-ambiguous"),
            "an untyped id is not authority while bot evidence is unavailable: \(resumedIDs)"
        )
        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-1")
    }

    /// The same untyped reference IS resumed once bot evidence is readable and
    /// the id is not a bot's — the escape hatch exists for a conversation the
    /// catalog has not indexed yet.
    func testUntypedReferenceKeepsTheEscapeHatchWithUsableEvidence() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-just-created"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-other")],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["stored-just-created"])
        XCTAssertEqual(harness.appState.activeSessionId, "stored-just-created")
    }

    /// A typed (v2) reference is authoritative on its own: it carries the kind
    /// the app recorded, so an unreadable roster does not demote it.
    func testTypedReferenceKeepsTheEscapeHatchWithoutEvidence() async {
        var resumedIDs: [String] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                ChatResumeStore(defaults: defaults).setLastSessionID("stored-typed", for: "default")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    throw RpcError(code: 5000, message: "state.db is locked")
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        XCTAssertFalse(harness.store.lastSession(for: "default")?.isUnverified ?? true)
        await harness.appState.refreshBotRoster()
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["stored-typed"])
    }

    /// `refreshBotRoster()` ALWAYS suspends (it creates or joins a task), so a
    /// routing attempt must re-prove it still owns the route after it returns.
    /// Without that check, a superseded attempt reads the verdict and writes its
    /// refusal over whatever the newer attempt is doing.
    func testSupersededRoutingAttemptStandsDownAfterTheRosterRefresh() async {
        var supersededDuringRefresh = false
        var appStateRef: AppState?
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                if !supersededDuringRefresh {
                    supersededDuringRefresh = true
                    // A newer tap (or any explicit navigation) takes the route
                    // while this attempt is suspended in its roster refresh.
                    _ = appStateRef?.requestOpenSession("ordinary-1")
                    // Let the newer navigation establish its transition.
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return BotRosterSnapshot(
                    bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            }
        ))
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.connection = connection
        appStateRef = harness.appState

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "stored-atlas", type: "approval")
        )

        XCTAssertTrue(supersededDuringRefresh)
        XCTAssertFalse(routed)
        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "This decision belongs to a Bot Chat. Open Bots to answer it.",
            "a superseded attempt must not publish its refusal over the newer navigation"
        )
        XCTAssertNotEqual(
            harness.appState.errorMessage,
            "Could not verify that workspace for this notification. Reconnect and try again."
        )
        XCTAssertEqual(harness.appState.activeProfile, "default")
    }

    /// An UNTYPED (v1) selection whose bot evidence is unreadable must not adopt
    /// a CATALOG row either: the row may be a bot chat this workspace cannot
    /// identify (a canonical chat whose title moved on wears no reserved title),
    /// so the selection falls through to the ordinary candidates instead.
    func testUntypedSelectionDoesNotAdoptACatalogRowWithoutEvidence() async {
        var resumedIDs: [String] = []
        // A lineage tip of a canonical chat: the stored value names its durable
        // row, and nothing in the title says "Bot Chat".
        let tipRow = SessionSummary(
            // The listing carries the canonical chat under the DURABLE id the
            // store persists, with the live runtime as an alias — so without the
            // authority gate the saved-id match resolves and adopts this row.
            id: "stored-of-the-tip",
            storedSessionId: nil,
            alternateIds: ["runtime-tip"],
            title: "Weekly digest",
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: 100,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: "canonical-root"
        )
        let ordinaryRow = makeSessionSummary(id: "ordinary-1", title: "Design review", lastActivityAt: 900)
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-of-the-tip"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in
                    [tipRow, ordinaryRow]
                },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    throw RpcError(code: 5000, message: "state.db is locked")
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // The untyped pointer names the tip's durable id, and the catalog lists
        // that row: without the authority gate the saved-id match would adopt it.
        harness.appState.sessions = [tipRow, ordinaryRow]
        await harness.appState.refreshBotRoster()
        guard case .failed = harness.appState.botModePhase else {
            return XCTFail("expected a failed probe, got \(harness.appState.botModePhase)")
        }
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedIDs,
            ["ordinary-1"],
            "an untyped id does not adopt a catalog row it cannot identify: \(resumedIDs)"
        )
    }

    /// The mirror: with usable evidence the same untyped pointer DOES select its
    /// catalog row (the row is not bot-owned, and the user asked to continue
    /// where they left off).
    func testUntypedSelectionAdoptsItsCatalogRowWithEvidence() async {
        var resumedIDs: [String] = []
        let storedRow = makeSessionSummary(id: "stored-plain", title: "Where I left off", lastActivityAt: 100)
        let ordinaryRow = makeSessionSummary(id: "ordinary-1", title: "Design review", lastActivityAt: 900)
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-plain"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [storedRow, ordinaryRow] },
                openSessionWithProfile: { _, id, _, _ in
                    resumedIDs.append(id)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "atlas", canonicalID: "stored-other")],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(resumedIDs, ["stored-plain"])
        XCTAssertEqual(harness.appState.activeSessionId, "stored-plain")
    }

    /// A selection recorded while Bot Mode could not be probed is a GUESS: a bot
    /// chat can be sitting in the workspace store during that window, so the
    /// write is recorded UNVERIFIED rather than as a typed ordinary
    /// conversation. Otherwise the next launch would trust the guess for good,
    /// and the catalog-lags escape hatch would carry it forward.
    func testEvidenceBlindSelectionIsRecordedUnverified() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                throw RpcError(code: 5000, message: "state.db is locked")
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        guard case .failed = harness.appState.botModePhase else {
            return XCTFail("expected a failed probe, got \(harness.appState.botModePhase)")
        }

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(harness.appState.activeSessionId, "ordinary-1")
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.isUnverified,
            true,
            "an evidence-blind write is unverified, not a typed ordinary selection"
        )

        // With the roster verified, the same flow records a TYPED selection, so
        // the escape hatch keeps working in the normal case.
        let verified = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [], supportsBotProtocol: false)
            }
        ))
        verified.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await verified.appState.refreshBotRoster()
        XCTAssertEqual(verified.appState.botModePhase, .available)

        await verified.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(verified.appState.activeSessionId, "ordinary-1")
        XCTAssertEqual(
            verified.store.lastSession(for: "default")?.isUnverified,
            false,
            "a selection recorded with verified evidence stays typed"
        )
    }

    /// Roster evidence belongs to the CONNECTION that produced it: a populated
    /// roster carried across a reconnect is not a fresh answer, and both the
    /// resume-path authority gates and the routing verdict read absence from it.
    func testRosterEvidenceIsVerifiedPerConnection() async {
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(
                    bots: [self.makeBot(name: "atlas", canonicalID: "stored-atlas")],
                    supportsBotProtocol: false
                )
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .ordinary,
            "a roster the server confirmed on this connection makes absence meaningful"
        )

        // A new connection must re-verify it: the roster stays on screen, but it
        // is no longer evidence about what the server knows now.
        harness.appState.unverifyBotRosterForCurrentConnectionForTesting()
        XCTAssertFalse(
            harness.appState.botRoster.isEmpty,
            "the roster is retained across the boundary…"
        )
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("analyst"),
            .unverifiable,
            "…but it is not absence evidence until the server confirms it again"
        )
    }

    /// A server-side profile name carrying incidental whitespace must behave
    /// identically everywhere it is consumed: the canonical-row hygiene check,
    /// the ownership verdict, and the profile the RPC actually addresses.
    func testPaddedBotProfileNameIsConsistentEverywhere() async {
        let padded = makeBot(name: "  Atlas  ", canonicalID: "stored-atlas")
        let harness = makeBotHarness(lifecycleOperations: ChatResumeLifecycleOperations(
            loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
            openSessionWithProfile: { _, id, _, _ in
                SessionResumeResult(
                    sessionId: id,
                    storedSessionId: id,
                    messages: [],
                    snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                )
            },
            refreshContext: { _, _ in },
            botRoster: { _ in
                BotRosterSnapshot(bots: [padded], supportsBotProtocol: false)
            }
        ))
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)

        // Every consumer treats "Atlas" as that bot's profile.
        XCTAssertEqual(
            harness.appState.profileOwnershipVerdictForTesting("Atlas"),
            .botOwned,
            "the ownership verdict trims the roster name"
        )
        XCTAssertEqual(
            harness.appState.botProfileMatchForTesting("Atlas")?.isExact,
            true,
            "and reports an exact match rather than a case-only one"
        )

        // The canonical-row hygiene rule agrees (rule 2: reserved title stamped
        // with a roster bot's profile).
        let canonicalRow = makeSessionSummary(
            id: "runtime-row",
            title: BotMode.canonicalChatTitle,
            storedID: nil,
            profile: "Atlas"
        )
        XCTAssertTrue(BotChatHygiene.isCanonicalBotChatRow(canonicalRow, roster: [padded]))
        XCTAssertTrue(
            BotChatHygiene.ordinaryResumeCandidates([canonicalRow], roster: [padded]).isEmpty
        )
    }

    /// Absence evidence decides something only for an UNVERIFIED reference, and
    /// when it does, it must be evidence from NOW: the roster is verified per
    /// connection, so a bot registered mid-session would be missing from it and a
    /// legacy pointer would look resolved. The resume path re-verifies in exactly
    /// that case — and then heals the pointer instead of adopting it.
    func testUnverifiedReferenceReverifiesRosterBeforeTrustingAbsence() async {
        var botRegistered = false
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-of-the-tip"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, profile in
                    resumedIDs.append(id)
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: botRegistered
                            ? [self.makeBot(name: "Atlas", canonicalID: "stored-of-the-tip")]
                            : [],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // Connect-time verification: the gateway knows no bots yet.
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)

        // The bot's canonical chat appears mid-session, under the id the legacy
        // pointer names.
        botRegistered = true
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedProfiles,
            ["Atlas"],
            "the re-verified roster identifies the pointer as a Bot Chat"
        )
        XCTAssertEqual(resumedIDs, ["stored-of-the-tip"])
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.kind,
            SessionReference.Kind.bot,
            "and the legacy pointer is healed rather than adopted as ordinary"
        )
    }

    /// A push carries the profile NAME. When that name is a bot's, it must not
    /// ride in under a workspace whose name differs only by case — least of all
    /// when the case-insensitive resolution lands on the ACTIVE workspace, which
    /// skips the cross-profile check entirely. It opens in Bots, under the
    /// bot's own profile.
    func testPushNamingBotProfileOpensInBotsEvenWhenItResolvesToTheActiveWorkspace() async {
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                defaults.set("atlas", forKey: "conduit.activeProfile")
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [self.makeSessionSummary(id: "ordinary-1", title: "Design review")] },
                openSessionWithProfile: { _, id, _, _ in
                    SessionResumeResult(
                        sessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: [self.makeBot(name: "Atlas", canonicalID: "stored-atlas")],
                        supportsBotProtocol: false
                    )
                },
                findBotChat: { _, _ in
                    [BotChatLookupRow(id: "stored-atlas", resolvedID: "atlas-tip", title: "Bot Chat")]
                }
            )
        )
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.client = HermesClient(connection: connection, profile: "atlas")
        harness.appState.connection = connection
        harness.appState.profiles = ["atlas"]
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.activeProfile, "atlas")

        let routed = await harness.appState.openNotificationTarget(
            ConduitNotificationTarget(profile: "Atlas", sessionId: "stored-atlas", type: "approval")
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(harness.appState.activeProfile, "atlas", "the colliding workspace is not used")
        XCTAssertEqual(harness.appState.activeBotChatProfile, "Atlas", "the bot's chat opens under the bot's own profile")
    }

    /// The catalog-PRESENT twin of the re-verification test, and the one that can
    /// tell stale evidence from fresh: the refreshed roster discovers the bot
    /// while the conversation's row is ALREADY in the catalog under a
    /// non-reserved title, so title hygiene cannot save it and the only thing
    /// standing between the workspace and the bot's conversation is that healing
    /// read the POST-refresh ownership. With a stale snapshot the row is adopted
    /// as an ordinary conversation of this workspace (workspace scope, no bot
    /// registration); with fresh evidence it heals to `.bot`, the Bot Mode open
    /// runs, and the resume addresses the bot's profile by its exact name.
    func testCatalogPresentBotChatHealsFromFreshlyVerifiedOwnership() async {
        var botRegistered = false
        var resumedIDs: [String] = []
        var resumedProfiles: [String?] = []
        // The canonical chat's row: listed under the durable id the stored
        // pointer names, with a title that says nothing about Bot Mode and a
        // lineage root for realism.
        let botRow = SessionSummary(
            id: "stored-of-the-tip",
            storedSessionId: nil,
            alternateIds: ["runtime-tip"],
            title: "Weekly digest",
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: 100,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: "canonical-root"
        )
        // A NEWER ordinary conversation: if the stale snapshot were used, the
        // bot row would not be recognised as bot-owned and would win the
        // saved-id match instead of healing.
        let newerOrdinary = makeSessionSummary(
            id: "ordinary-newer",
            title: "Design review",
            lastActivityAt: 900
        )
        let harness = makeBotHarness(
            configureDefaults: { defaults in
                // An UNVERIFIED (v1) selection naming the bot chat's row.
                defaults.set(try? JSONSerialization.data(withJSONObject: [
                    "version": 1,
                    "behavior": "continueWhereLeftOff",
                    "lastSessionIDsByProfile": ["default": "stored-of-the-tip"],
                    "snapshots": []
                ]), forKey: ChatResumeStore.defaultStorageKey)
            },
            lifecycleOperations: ChatResumeLifecycleOperations(
                loadCatalog: { _, _ in [botRow, newerOrdinary] },
                openSessionWithProfile: { _, id, _, profile in
                    resumedIDs.append(id)
                    resumedProfiles.append(profile)
                    return SessionResumeResult(
                        sessionId: id,
                        storedSessionId: id,
                        messages: [],
                        snapshot: SessionRuntimeSnapshot(object: ["running": .bool(false)])
                    )
                },
                refreshContext: { _, _ in },
                botRoster: { _ in
                    BotRosterSnapshot(
                        bots: botRegistered
                            ? [self.makeBot(name: "Atlas", canonicalID: "stored-of-the-tip")]
                            : [],
                        supportsBotProtocol: false
                    )
                }
            )
        )
        harness.appState.client = HermesClient(
            connection: HermesConnection(baseUrl: "https://one.example", ticket: "ticket"),
            profile: "default"
        )
        // Connect-time verification knows no bots; the catalog already carries
        // the canonical chat's row.
        await harness.appState.refreshBotRoster()
        XCTAssertEqual(harness.appState.botModePhase, .available)
        XCTAssertEqual(harness.appState.botRoster.map(\.name), [])
        XCTAssertTrue(harness.store.lastSession(for: "default")?.isUnverified ?? false)

        // The bot appears on the gateway mid-session, and only the sync's own
        // re-verification can see it.
        botRegistered = true
        harness.appState.activeSessionId = nil

        await harness.appState.syncSession(
            purpose: .automaticReturn,
            using: nil,
            automaticWorkToken: nil
        )

        XCTAssertEqual(
            resumedProfiles,
            ["Atlas"],
            "the resume addresses the BOT's profile by its exact name, which a stale snapshot cannot produce"
        )
        XCTAssertEqual(
            resumedIDs,
            ["stored-of-the-tip"],
            "the bot chat is resumed, not the newer ordinary conversation"
        )
        XCTAssertEqual(
            harness.store.lastSession(for: "default")?.kind,
            SessionReference.Kind.bot,
            "and the unverified selection is healed to `.bot`"
        )
        XCTAssertEqual(
            harness.appState.botConversationProfileForTesting("stored-of-the-tip"),
            "Atlas",
            "the bot scope is registered for later re-resumes"
        )
        XCTAssertEqual(
            harness.appState.activeSessionTitle,
            "Atlas",
            "and the bot's label is applied to the restored conversation"
        )
    }

    // MARK: - harness

    /// The UserDefaults suite of the most recent harness, so tests can pin
    /// PERSISTED state (e.g. the active-session title cache), not just the
    /// visible string.
    private var lastHarnessDefaults: UserDefaults?

    /// Builds an AppState over a private defaults suite. `reusing` supplies an
    /// EXISTING suite so a test can simulate a relaunch (a second process
    /// reading the same persisted state); the caller owns that suite's
    /// teardown in that case.
    private func makeBotHarness(
        configureDefaults: (UserDefaults) -> Void = { _ in },
        sessionCatalogLoader: ((Bool) async throws -> [SessionSummary])? = nil,
        reusing reusedDefaults: UserDefaults? = nil,
        sessionPresentationCache: SessionPresentationCache = .shared,
        lifecycleOperations: ChatResumeLifecycleOperations
    ) -> (appState: AppState, store: ChatResumeStore) {
        let defaults: UserDefaults
        if let reusedDefaults {
            defaults = reusedDefaults
        } else {
            let suite = "BotModeTests.\(UUID().uuidString)"
            guard let created = UserDefaults(suiteName: suite) else {
                fatalError("Failed to create test UserDefaults suite")
            }
            addTeardownBlock {
                created.removePersistentDomain(forName: suite)
            }
            defaults = created
        }
        lastHarnessDefaults = defaults
        configureDefaults(defaults)
        let store = ChatResumeStore(defaults: defaults)
        let coordinator = ChatResumeCoordinator(store: store)
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: coordinator,
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            // Hermetic: never the simulator Keychain's registry (a signed
            // host shares it with the installed app).
            dashboardRegistry: SavedDashboardRegistry(),
            clearSessionPresentationCache: {},
            sessionCatalogLoader: sessionCatalogLoader,
            chatResumeLifecycleOperations: lifecycleOperations,
            sessionPresentationCache: sessionPresentationCache
        )
        appState.isConnected = true
        return (appState, store)
    }

    // MARK: - fixtures

    private func makeBot(
        name: String,
        pinned: Bool = false,
        canonicalID: String? = nil,
        resolvedID: String? = nil,
        canonicalLastActive: Double? = nil,
        lastActive: Double? = nil,
        botTitle: String? = nil,
        hasAvatar: Bool = false,
        appearanceColor: String? = nil
    ) -> BotProfile {
        let resolvedCanonicalID = canonicalID
            ?? (canonicalLastActive != nil ? "stored-\(name)" : nil)
        return BotProfile(
            name: name,
            botTitle: botTitle,
            displayName: name,
            profileDescription: "",
            model: nil,
            provider: nil,
            hasAvatar: hasAvatar,
            isPinned: pinned,
            isHiddenByMeta: false,
            appearanceColor: appearanceColor,
            canonicalSession: resolvedCanonicalID.map { id in
                BotCanonicalSession(
                    id: id,
                    resolvedID: resolvedID,
                    lastActive: canonicalLastActive,
                    preview: nil
                )
            },
            lastActive: lastActive
        )
    }

    private func makeSessionSummary(
        id: String,
        title: String,
        storedID: String? = nil,
        profile: String? = "default",
        lastActivityAt: TimeInterval? = nil
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: storedID,
            alternateIds: [],
            title: title,
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: lastActivityAt,
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }
}
