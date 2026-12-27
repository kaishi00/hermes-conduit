import XCTest
@testable import Conduit

private typealias State = HermesTurnAttributes.ContentState
private let now = Date(timeIntervalSince1970: 1_800_000_000)

/// How a chat's stream moves a running turn's Lock Screen state (#605).
/// An extension of an existing class, so the CI planner's lanes stay within
/// their batch budget.
extension WidgetLaunchLinkTests {
    func testLiveTurnToolsCountAndShowOnlyTheirCategory() throws {
        var state = State(phase: .thinking)
        state = try XCTUnwrap(LiveTurnProgress.applying(.toolStart(sessionId: "s", toolName: "terminal", toolInput: "rm -rf build"), to: state))
        XCTAssertEqual(state.turnPhase, .tool)
        XCTAssertEqual(state.toolCategory, .terminal)
        XCTAssertEqual(state.tools, 1)
        state = try XCTUnwrap(LiveTurnProgress.applying(.toolStart(sessionId: "s", toolName: "mcp_github_create_issue", toolInput: nil), to: state))
        XCTAssertEqual(state.toolCategory, .connector)
        XCTAssertEqual(state.tools, 2)
        state = try XCTUnwrap(LiveTurnProgress.applying(.toolComplete(sessionId: "s", toolName: "mcp_github_create_issue", toolOutput: "ok"), to: state))
        XCTAssertEqual(state.turnPhase, .thinking)
        XCTAssertNil(state.tool)
        XCTAssertEqual(state.tools, 2)
    }

    func testLiveTurnClarifyWaitsOnTheUserWithoutCountingATool() throws {
        let state = try XCTUnwrap(LiveTurnProgress.applying(.toolStart(sessionId: "s", toolName: "clarify", toolInput: nil), to: State(phase: .thinking)))
        XCTAssertEqual(state.turnPhase, .input)
        XCTAssertEqual(state.tools, 0)
    }

    func testLiveTurnRepeatedDeltasChangeNothing() throws {
        let writing = try XCTUnwrap(LiveTurnProgress.applying(.messageDelta(sessionId: "s", text: "Hel"), to: State(phase: .thinking)))
        XCTAssertEqual(writing.turnPhase, .writing)
        XCTAssertNil(LiveTurnProgress.applying(.messageDelta(sessionId: "s", text: "lo"), to: writing))
    }

    func testLiveTurnInterimCommentaryIsWriting() throws {
        // On the Codex runtime commentary arrives only as message.interim.
        let writing = try XCTUnwrap(LiveTurnProgress.applying(
            .messageInterim(sessionId: "s", text: "Looking at the logs", alreadyStreamed: false),
            to: State(phase: .thinking)
        ))
        XCTAssertEqual(writing.turnPhase, .writing)
    }

    func testLiveTurnContextIsAWholeBoundedPercent() throws {
        let state = try XCTUnwrap(LiveTurnProgress.applying(.contextUpdate(sessionId: "s", percent: 41.6, used: 41_600, max: 100_000), to: State(phase: .thinking)))
        XCTAssertEqual(state.context, 42)
        let capped = try XCTUnwrap(LiveTurnProgress.applying(.contextUpdate(sessionId: "s", percent: 130, used: 1, max: 1), to: state))
        XCTAssertEqual(capped.context, 100)
        let huge = try XCTUnwrap(LiveTurnProgress.applying(.contextUpdate(sessionId: "s", percent: 1e20, used: 1, max: 1), to: State(phase: .thinking)))
        XCTAssertEqual(huge.context, 100, "a huge value is clamped, never trapped on")
    }

    func testLiveTurnTheTurnEndsWithItsOutcomeAndTime() throws {
        let running = State(phase: .tool, tool: .web, tools: 3, context: 20)
        let done = try XCTUnwrap(LiveTurnProgress.applying(.messageComplete(sessionId: "s", messageId: nil, content: "Hi", reasoning: nil), to: running, now: now))
        XCTAssertEqual(done.turnPhase, .done)
        XCTAssertNil(done.tool)
        XCTAssertEqual(done.tools, 3)
        XCTAssertEqual(done.endDate, now)
        XCTAssertEqual(LiveTurnProgress.applying(.messageError(sessionId: "s", message: "boom"), to: running, now: now)?.turnPhase, .failed)
        XCTAssertEqual(LiveTurnProgress.applying(.messageInterrupted(sessionId: "s"), to: running, now: now)?.turnPhase, .stopped)
        XCTAssertEqual(LiveTurnProgress.applying(.sessionBusy(sessionId: "s", busy: false), to: running, now: now)?.turnPhase, .done)
        XCTAssertNil(LiveTurnProgress.applying(.sessionBusy(sessionId: "s", busy: true), to: running, now: now))
    }

    func testLiveTurnAWithdrawnRequestGoesBackToThinkingOnlyWhileWaiting() throws {
        let waiting = State(phase: .approval)
        let resumed = try XCTUnwrap(LiveTurnProgress.applying(.approvalWithdrawn(sessionId: "s", requestId: "r", reason: "resolved"), to: waiting))
        XCTAssertEqual(resumed.turnPhase, .thinking)
        XCTAssertNil(LiveTurnProgress.applying(.approvalWithdrawn(sessionId: "s", requestId: "r", reason: "resolved"), to: State(phase: .tool, tool: .files)))
        XCTAssertNil(LiveTurnProgress.applying(.sessionBusy(sessionId: "s", busy: false), to: waiting), "a pending approval outlasts an idle report")
    }

    func testLiveTurnHeldEventsSkipThePreviousTurnsEnd() {
        let oldEnd = StreamEvent.messageComplete(sessionId: "s", messageId: nil, content: "Old", reasoning: nil)
        let tool = StreamEvent.toolStart(sessionId: "s", toolName: "terminal", toolInput: nil)
        let held = LiveTurnProgress.newTurnEvents([oldEnd, .messageStart(sessionId: "s"), tool])
        XCTAssertEqual(held.count, 2, "only what follows the new turn's start")
        XCTAssertTrue(LiveTurnProgress.newTurnEvents([tool, oldEnd]).isEmpty, "without a start, it's all the turn before")
    }

    /// The relay's push carries this JSON; ActivityKit decodes it into
    /// `ContentState` (relay `liveActivityPush`).
    func testLiveTurnTheRelayContentStateDecodes() throws {
        let json = #"{"phase":"done","tools":2,"context":31,"endedAt":1800000000}"#
        let state = try JSONDecoder().decode(State.self, from: Data(json.utf8))
        XCTAssertEqual(state.turnPhase, .done)
        XCTAssertEqual(state.tools, 2)
        XCTAssertEqual(state.context, 31)
        XCTAssertEqual(state.endDate, now)
        let unknown = try JSONDecoder().decode(State.self, from: Data(#"{"phase":"pondering","tools":0}"#.utf8))
        XCTAssertEqual(unknown.turnPhase, .thinking)
        XCTAssertNil(unknown.toolCategory)
    }

    func testLiveTurnToolCategoriesMatchThePlugin() {
        XCTAssertEqual(HermesToolCategory(toolName: "browser_click"), .browser)
        XCTAssertEqual(HermesToolCategory(toolName: "web_search"), .web)
        XCTAssertEqual(HermesToolCategory(toolName: "conduit_calendar"), .phone)
        XCTAssertEqual(HermesToolCategory(toolName: "delegate_task"), .agents)
        XCTAssertEqual(HermesToolCategory(toolName: "something_private"), .tool)
        XCTAssertEqual(HermesToolCategory(toolName: "todo_lists"), .tool)
        XCTAssertEqual(HermesTurnCopy.statusKey(State(phase: .tool, tool: .web)), "Searching the web")
        XCTAssertEqual(HermesTurnCopy.statusKey(State(phase: .done)), "Finished")
    }

    /// Newer Hermes renamed three tools: the card says the same under both
    /// names, as the plugin's list does.
    func testLiveTurnARenamedToolKeepsItsCategory() throws {
        for (new, old, category) in [("todo_list", "todo", HermesToolCategory.planning),
                                     ("cronjob_manage", "cronjob", .schedule), ("process_manage", "process", .terminal)] {
            for name in [new, old] {
                let state = try XCTUnwrap(LiveTurnProgress.applying(.toolStart(sessionId: "s", toolName: name, toolInput: nil), to: State(phase: .thinking)))
                XCTAssertEqual(state.toolCategory, category, name)
            }
        }
    }

    /// The card formats its tool count, context share and timer by the
    /// widgets' rule, so a pinned language the bundle doesn't ship falls
    /// back with its words instead of formatting in a language it can't show.
    func testLiveTurnNumbersFollowTheWidgetsLocaleRule() {
        for language in ["system", "", "de", "xx"] {
            XCTAssertEqual(HermesTurnCopy.locale(language).identifier,
                           WidgetLocalization.locale(language: language).identifier, language)
        }
        // Through the strings: a pinned language the bundle doesn't ship
        // reads exactly as following the system does, words and digits.
        XCTAssertEqual(HermesTurnCopy.tools(1_234, language: "xx"), HermesTurnCopy.tools(1_234, language: "system"))
        XCTAssertEqual(HermesTurnCopy.context(42, language: "xx"), HermesTurnCopy.context(42, language: "system"))
        // And its locale is a language the bundle ships.
        let shipped = Set(Bundle.main.localizations.map { Locale.Language(identifier: $0).languageCode?.identifier })
        XCTAssertTrue(shipped.contains(HermesTurnCopy.locale("xx").language.languageCode?.identifier),
                      HermesTurnCopy.locale("xx").identifier)
    }

    /// The card's profile glow: `#rrggbb` parses, anything else falls back
    /// to gold, and an activity an older build started (no profile keys)
    /// still decodes.
    func testLiveTurnProfileGlowParsesAndOlderAttributesDecode() throws {
        let link = try XCTUnwrap(URL(string: "conduit://session/s"))
        var attributes = HermesTurnAttributes(chatTitle: "Chat", startedAt: now, language: "system", link: link, sessionIDs: ["s"], profileName: "Hermes", glowHex: "#c83a3a")
        let glow = try XCTUnwrap(attributes.glowColor)
        XCTAssertEqual(glow.red, 200.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(glow.green, 58.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(glow.blue, 58.0 / 255, accuracy: 0.0001)
        attributes.glowHex = "#C83A3A\n"
        XCTAssertEqual(try XCTUnwrap(attributes.glowColor).red, 200.0 / 255, accuracy: 0.0001, "uppercase and a trailing newline parse")
        attributes.glowHex = "nope"
        XCTAssertNil(attributes.glowColor)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(attributes)) as? [String: Any])
        object["profileName"] = nil
        object["glowHex"] = nil
        let older = try JSONDecoder().decode(HermesTurnAttributes.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(older.chatTitle, "Chat")
        XCTAssertNil(older.profileName)
        XCTAssertNil(older.glowColor)
    }

    /// A turn that ended while Conduit was closed (or in a chat not on
    /// screen, with no relay to end it) may be over once the live registry
    /// shows its chat isn't running, but only on its own dashboard and
    /// profile, and not in the first moments of the turn.
    func testLiveTurnEndsWhenTheRegistryNoLongerRunsItsChat() throws {
        let start = now
        let link = try XCTUnwrap(URL(string: "conduit://session/rt?profile=default"))
        let attributes = HermesTurnAttributes(chatTitle: "Chat", startedAt: start, language: "system", link: link, sessionIDs: ["rt", "stored"], dashboardID: "D1")
        let running = HermesTurnAttributes.ContentState(phase: .thinking)
        func verdict(_ live: Set<String>, profile: String = "default", dashboard: String? = "D1", after seconds: TimeInterval = 120, state: HermesTurnAttributes.ContentState? = nil, attributes a: HermesTurnAttributes? = nil) -> LiveTurnProgress.RegistryVerdict {
            LiveTurnProgress.registryVerdict(attributes: a ?? attributes, state: state ?? running, liveSessionIDs: live, profile: profile, dashboardID: dashboard, now: start.addingTimeInterval(seconds), grace: LiveTurnActivities.registryGrace)
        }
        XCTAssertEqual(verdict([]), .absent, "Its chat isn't running any more")
        XCTAssertEqual(verdict(["other"]), .absent)
        XCTAssertEqual(verdict(["stored"]), .running, "Still running under its stored id")
        XCTAssertEqual(verdict(["rt"], after: 10), .running)
        XCTAssertEqual(verdict([], after: 10), .unknown, "A snapshot right after the prompt can predate the turn")
        XCTAssertEqual(verdict([], profile: "work"), .unknown, "Another profile's snapshot says nothing about it")
        XCTAssertEqual(verdict([], dashboard: "D2"), .unknown, "Another dashboard's snapshot says nothing about it")
        XCTAssertEqual(verdict([], state: LiveTurnProgress.finished(running, .done, now: start)), .unknown, "Already ended")

        var older = attributes
        older.dashboardID = nil
        XCTAssertEqual(verdict([], dashboard: "D2", attributes: older), .absent, "An older build's activity goes by its chat ids")
        XCTAssertEqual(
            LiveTurnProgress.registryVerdict(attributes: older, state: running, liveSessionIDs: [], profile: "default", dashboardID: "D2",
                                             now: start.addingTimeInterval(120), grace: LiveTurnActivities.registryGrace, namedOnly: true),
            .unknown, "another combined dashboard's snapshot leaves a card naming no dashboard to the screen's")
        XCTAssertEqual(
            LiveTurnProgress.registryVerdict(attributes: attributes, state: running, liveSessionIDs: [], profile: "default", dashboardID: "D1",
                                             now: start.addingTimeInterval(120), grace: LiveTurnActivities.registryGrace, namedOnly: true),
            .absent, "and settles one naming it")

        let rows = [
            LiveSessionStatus(runtimeSessionId: "a", storedSessionId: "a-stored", status: "working"),
            LiveSessionStatus(runtimeSessionId: "b", storedSessionId: "", status: "waiting"),
            LiveSessionStatus(runtimeSessionId: "c", storedSessionId: "c-stored", status: "starting"),
            LiveSessionStatus(runtimeSessionId: "d", storedSessionId: "d-stored", status: "idle"),
        ]
        XCTAssertEqual(AppState.liveTurnSessionIDs(rows), ["a", "a-stored", "b", "c", "c-stored"], "Idle sessions have no turn")

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(attributes)) as? [String: Any])
        object["dashboardID"] = nil
        XCTAssertNil(try JSONDecoder().decode(HermesTurnAttributes.self, from: JSONSerialization.data(withJSONObject: object)).dashboardID, "An older build's activity decodes")
    }

    /// One snapshot without the chat (a gateway restarting can serve an
    /// empty registry) doesn't end the turn: the absence has to last from
    /// one snapshot to another `registryAbsenceSpan` later, with none in
    /// between that runs it.
    func testLiveTurnEndsOnlyWhenItsChatStaysOutOfTheRegistry() {
        let span = LiveTurnActivities.registryAbsenceSpan
        func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

        var absences = LiveTurnProgress.RegistryAbsences()
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(0), span: span), .started, "Absent once: still running, a recheck is due")
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(span), span: span), .over, "Absent twice: over")

        absences = LiveTurnProgress.RegistryAbsences()
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(0), span: span), .started)
        XCTAssertEqual(absences.record(.running, for: "a", at: at(4), span: span), .none)
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(span), span: span), .started, "Absent, running, absent: still running")
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(2 * span), span: span), .over)

        absences = LiveTurnProgress.RegistryAbsences()
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(0), span: span), .started)
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(1), span: span), .none, "Reads at the same moment count once")
        XCTAssertEqual(absences.record(.unknown, for: "a", at: at(4), span: span), .none)
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(span), span: span), .over, "Another profile's snapshot in between changes nothing")
        XCTAssertEqual(absences.record(.absent, for: "b", at: at(span), span: span), .started, "Counted per activity")

        absences.forget("b")
        XCTAssertEqual(absences.record(.absent, for: "b", at: at(3 * span), span: span), .started, "An ended activity's absence is gone")

        absences = LiveTurnProgress.RegistryAbsences()
        let long = span * LiveTurnProgress.RegistryAbsences.staleSpans + 1
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(0), span: span), .started)
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(long), span: span), .started, "An absence seen long ago starts over")
        XCTAssertEqual(absences.record(.absent, for: "a", at: at(long + span), span: span), .over)
    }

    /// Which turns ending a dashboard's activities ends: its own and an
    /// older build's, except, when asked, those whose token the relay
    /// installation still in use took.
    func testEndingADashboardsTurnsKeepsOnlyThoseTheRelayCanEnd() {
        func ends(_ own: String?, token: String?, keeping: Bool, current: String? = "I1") -> Bool {
            LiveTurnActivities.endsTurn(activityDashboardID: own, tokenInstallationID: token, ofDashboard: "D1", keepingThoseOnRelay: keeping, currentInstallationID: current)
        }
        XCTAssertTrue(ends("D1", token: nil, keeping: false))
        XCTAssertTrue(ends("D1", token: "I1", keeping: false), "Disconnect and Sign Out end them all")
        XCTAssertFalse(ends("D2", token: nil, keeping: false), "Another dashboard's stay")
        XCTAssertTrue(ends(nil, token: nil, keeping: false), "An older build's activity names no dashboard")
        XCTAssertFalse(ends("D1", token: "I1", keeping: true), "The plugin still ends it by push")
        XCTAssertTrue(ends("D1", token: nil, keeping: true), "The relay never took its token")
        XCTAssertTrue(ends("D1", token: "I1", keeping: true, current: nil), "Notifications turned off: the installation is gone")
        XCTAssertTrue(ends("D1", token: "I1", keeping: true, current: "I2"), "Moved to another relay: its token isn't there")
        XCTAssertFalse(ends("D2", token: nil, keeping: true))
    }

    /// A token no relay installation took yet is sent again when Conduit is
    /// back on screen (#1361); one without a token waits for it.
    func testOnlyATokenNoRelayTookIsRegisteredAgain() {
        XCTAssertTrue(LiveTurnActivities.needsRegistration(pushToken: "aa", tokenInstallationID: nil))
        XCTAssertFalse(LiveTurnActivities.needsRegistration(pushToken: "aa", tokenInstallationID: "I1"))
        XCTAssertFalse(LiveTurnActivities.needsRegistration(pushToken: nil, tokenInstallationID: nil))
    }

    /// The relay hears how long ago the activity started, so it can end one
    /// whose turn ended first (#1361): never negative or unreadable.
    func testLiveActivityStartedAgoIsNeverNegativeOrUnreadable() {
        XCTAssertEqual(PushNotificationService.liveActivityStartedAgo(12.5), 12.5)
        XCTAssertEqual(PushNotificationService.liveActivityStartedAgo(-3), 0, "The clock moved back")
        XCTAssertEqual(PushNotificationService.liveActivityStartedAgo(.nan), 0)
        XCTAssertEqual(PushNotificationService.liveActivityStartedAgo(.infinity), 0)
    }

    /// Only a relay that took a Live Activity token counts as a route the
    /// plugin can end activities through; an error or no answer settles
    /// nothing.
    func testLiveActivityRouteIsConfirmedOnlyByASuccessfulRegistration() {
        XCTAssertEqual(PushNotificationService.liveActivityRouteExists(registrationStatus: 200), true)
        XCTAssertEqual(PushNotificationService.liveActivityRouteExists(registrationStatus: 204), true)
        XCTAssertEqual(PushNotificationService.liveActivityRouteExists(registrationStatus: 404), false)
        XCTAssertNil(PushNotificationService.liveActivityRouteExists(registrationStatus: 500))
        XCTAssertNil(PushNotificationService.liveActivityRouteExists(registrationStatus: 401))
    }
    /// A card's tap opens the chat by its stored id: the runtime id the
    /// turn was sent on stops resolving once Hermes reaps that runtime, and
    /// the chat then read "That chat is no longer available".
    @MainActor
    func testLiveTurnCardLinksTheChatByItsStoredID() {
        let suite = "WidgetLaunchLinkTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No test defaults") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.sessions = [SessionSummary(
            id: "rt", storedSessionId: "stored", alternateIds: ["stored"], title: "Chat", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: true, isArchived: false,
            lineageRootId: nil
        )]
        XCTAssertEqual(appState.liveActivityLinkSessionID(for: "rt"), "stored")
        XCTAssertEqual(appState.liveActivityLinkSessionID(for: "unknown"), "unknown", "Nothing known: the id it was sent on")
    }

    /// A card an older build left up names the runtime id; the other ids it
    /// carries find the chat once the list no longer knows that runtime.
    @MainActor
    func testLiveTurnCardOffersItsOtherIDsForAReapedRuntime() throws {
        let link = try XCTUnwrap(URL(string: "conduit://session/rt?profile=default"))
        let card = HermesTurnAttributes(chatTitle: "Chat", startedAt: now, language: "system", link: link, sessionIDs: ["rt", "stored"], dashboardID: "D1")
        let other = HermesTurnAttributes(chatTitle: "Other", startedAt: now, language: "system", link: try XCTUnwrap(URL(string: "conduit://session/x")), sessionIDs: ["x", "y"])
        func ids(_ id: String, profile: String = "default", dashboard: String? = "D1", in cards: [HermesTurnAttributes]) -> [String] {
            LiveTurnActivities.sessionIDs(linkedTo: id, profile: profile, dashboardID: dashboard, in: cards)
        }
        XCTAssertEqual(ids("rt", in: [other, card]), ["stored"])
        XCTAssertEqual(ids("nope", in: [other, card]), [])
        XCTAssertEqual(ids("", in: [card]), [])
        XCTAssertEqual(ids("rt", dashboard: "D2", in: [card]), [], "Another dashboard's card says nothing here")
        XCTAssertEqual(ids("rt", profile: "work", in: [card]), [], "Nor another profile's")
        XCTAssertEqual(ids("rt", profile: "Default ", in: [card]), ["stored"], "Profiles match as they do elsewhere")
        XCTAssertEqual(ids("x", profile: "work", dashboard: nil, in: [other]), ["y"], "An older card naming neither counts")
        // The reaped runtime is in no row; its stored id is.
        let row = SessionSummary(
            id: "stored", alternateIds: [], title: "Chat", model: "Hermes", updatedLabel: "now",
            profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
        )
        XCTAssertNil(AppState.linkedSessionTarget("rt", rows: [row], aliases: VoiceSessionAliases()))
        XCTAssertEqual(AppState.linkedSessionTarget("stored", rows: [row], aliases: VoiceSessionAliases()), "stored")
        // A list read before the reaping still names the dead runtime: the
        // open resumes the row's stored id, which Hermes always knows.
        let stale = SessionSummary(
            id: "rt", storedSessionId: "stored", alternateIds: ["stored"], title: "Chat", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: true, isArchived: false,
            lineageRootId: nil
        )
        let target = try XCTUnwrap(AppState.linkedSessionTarget("stored", rows: [stale], aliases: VoiceSessionAliases()))
        XCTAssertEqual(target, "rt")
        XCTAssertEqual(AppState.linkedResumeID(target, matching: "stored", rows: [stale]), "stored")
        XCTAssertEqual(AppState.linkedResumeID("stored", matching: "stored", rows: [row]), "stored", "A row without a stored id resumes by its own")
        // Another profile's row with the same runtime id doesn't lend its stored id.
        let foreignRow = SessionSummary(
            id: "rt", storedSessionId: "elsewhere", alternateIds: [], title: "Other", model: "Hermes",
            updatedLabel: "now", profile: "work", source: .chat, isActive: true, isArchived: false,
            lineageRootId: nil
        )
        XCTAssertEqual(AppState.linkedResumeID("rt", matching: "stored", rows: [foreignRow, stale]), "stored")
        // A card's runtime id Hermes has since given another chat loses to
        // the link's stored id.
        XCTAssertEqual(AppState.linkedSessionCandidates(["rt", "stored", "rt", ""], rows: [foreignRow, stale]), ["stored", "rt"])
        XCTAssertEqual(AppState.linkedSessionCandidates(["rt", "stored"], rows: []), ["rt", "stored"], "No row to tell them apart keeps the order")
        XCTAssertEqual(AppState.linkedSessionCandidates(["rt", "stored"], rows: [row]), ["stored", "rt"], "A row without a stored id is durable by its own")
        // A voice alias found the row: its stored id still resumes it.
        let aliasedRow = SessionSummary(
            id: "rt2", storedSessionId: "stored", alternateIds: [], title: "Chat", model: "Hermes",
            updatedLabel: "now", profile: "default", source: .chat, isActive: true, isArchived: false,
            lineageRootId: nil
        )
        XCTAssertEqual(AppState.linkedResumeID("rt2", matching: "rt", "stored", rows: [aliasedRow]), "stored")
        XCTAssertEqual(AppState.linkedResumeID("rt2", matching: "rt", rows: [aliasedRow]), "rt2", "Nothing ties the row to the id")
    }

    /// #4122 review: a recovered send starts its activity only when the turn
    /// is its own or no activity is showing, so a newer turn keeps its one.
    func testARecoveredSendStartsAnActivityOnlyWhenNoneIsShowing() {
        XCTAssertTrue(LiveTurnActivities.startsRecoveredActivity(sameTurn: true, hasActivity: false))
        XCTAssertTrue(LiveTurnActivities.startsRecoveredActivity(sameTurn: true, hasActivity: true))
        XCTAssertTrue(LiveTurnActivities.startsRecoveredActivity(sameTurn: false, hasActivity: false))
        XCTAssertFalse(LiveTurnActivities.startsRecoveredActivity(sameTurn: false, hasActivity: true))
    }

    /// Cao Junyao 2026-12-19: iOS put the first card started on top, so the
    /// newest turn sat under older, finished ones. A newer start scores
    /// higher, and the score is the relay's (seconds since 1970).
    func testANewerTurnsCardScoresAboveAnOlderOne() {
        let older = Date(timeIntervalSince1970: 1_800_000_000)
        let newer = older.addingTimeInterval(1)
        XCTAssertGreaterThan(
            LiveTurnActivities.relevanceScore(startedAt: newer),
            LiveTurnActivities.relevanceScore(startedAt: older)
        )
        XCTAssertEqual(LiveTurnActivities.relevanceScore(startedAt: older), 1_800_000_000)
    }

    /// ActivityKit can hold up whoever subscribes for good, which on the
    /// main thread had iOS stop Conduit (builds 308 and 313).
    @MainActor
    func testLiveTurnUpdatesAreSubscribedOffTheMainThreadAndHandedOverOnIt() async {
        let subscribed = SubscribedThread()
        var taken: [Int] = []
        await LiveTurnActivities.follow({ ThreadNotingUpdates(noted: subscribed) }) { value in
            MainActor.assertIsolated()
            taken.append(value)
            return value < 2
        }.value
        XCTAssertEqual(subscribed.wasMain, false)
        XCTAssertEqual(taken, [1, 2], "In order, until told to stop")
    }

    func testLiveTurnPushTokenHexAndRegistrationDeduplication() {
        XCTAssertEqual(LiveTurnActivities.hexToken(Data([0x0a, 0xbc, 0x01, 0xff])), "0abc01ff")

        // Seeded token with no registration yet needs registration.
        XCTAssertTrue(LiveTurnActivities.needsRegistration(pushToken: "tok1", tokenInstallationID: nil))
        XCTAssertTrue(LiveTurnActivities.needsRegistration(pushToken: "tok1", tokenInstallationID: nil, registeringToken: nil))
        // In-flight registration for the same token is deduplicated.
        XCTAssertFalse(LiveTurnActivities.needsRegistration(pushToken: "tok1", tokenInstallationID: nil, registeringToken: "tok1"))
        XCTAssertFalse(LiveTurnActivities.shouldStartRegistration(pushToken: "tok1", tokenInstallationID: nil, registeringToken: "tok1", candidateToken: "tok1"))
        // Already registered for the same token is skipped.
        XCTAssertFalse(LiveTurnActivities.shouldStartRegistration(pushToken: "tok1", tokenInstallationID: "inst-1", registeringToken: nil, candidateToken: "tok1"))
        // A rotated token still starts registration even while an older one was registered or in flight.
        XCTAssertTrue(LiveTurnActivities.shouldStartRegistration(pushToken: "tok1", tokenInstallationID: "inst-1", registeringToken: nil, candidateToken: "tok2"))
        XCTAssertTrue(LiveTurnActivities.shouldStartRegistration(pushToken: "tok1", tokenInstallationID: nil, registeringToken: "tok1", candidateToken: "tok2"))
    }

    func testUsageWidgetOpenLinkRoundTripsWorkspace() throws {
        let workspace = WidgetWorkspaceID(dashboardID: UUID(uuidString: "00000000-0000-0000-0000-000000002796")!, profile: "work")
        let link = try XCTUnwrap(WidgetLaunchLink(action: .open, workspace: workspace, reference: nil))
        let parsed = try XCTUnwrap(WidgetLaunchLink(url: link.url))
        XCTAssertEqual(parsed, link)
        XCTAssertEqual(parsed.action, .open)
        XCTAssertEqual(parsed.workspace, workspace)
    }
}

private final class SubscribedThread: @unchecked Sendable {
    /// Written once, before the updates it is read after.
    var wasMain: Bool?
}

/// 1, 2, 3, noting which thread asked for them.
private struct ThreadNotingUpdates: AsyncSequence, Sendable {
    typealias Element = Int
    let noted: SubscribedThread

    struct AsyncIterator: AsyncIteratorProtocol {
        var last = 0
        mutating func next() async -> Int? {
            guard last < 3 else { return nil }
            last += 1
            return last
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        noted.wasMain = Thread.isMainThread
        return AsyncIterator()
    }
}
