//
//  HandsFreeProfileTests.swift
//  ConduitTests
//
//  Calls started away from the iPhone's screen run on the hands-free
//  profile (#1564): a Watch call's jobs run there without the iPhone
//  switching, and a choice the dashboard no longer has follows the iPhone.
//

import UIKit
import XCTest
@testable import Conduit

@MainActor
extension VoiceConversationControllerTests {
    func testTheHandsFreeProfileFollowsTheIPhoneUntilOneIsPicked() {
        let profiles = ["default", "work", "Personal"]
        XCTAssertEqual(AppState.handsFreeProfile(choice: nil, profiles: profiles, active: "work"), "work")
        XCTAssertEqual(AppState.handsFreeProfile(choice: "personal", profiles: profiles, active: "work"), "Personal",
                       "the dashboard's own spelling")
        XCTAssertEqual(AppState.handsFreeProfile(choice: "gone", profiles: profiles, active: "work"), "work",
                       "a profile the dashboard no longer has follows the iPhone")
        XCTAssertEqual(AppState.handsFreeProfile(choice: "personal", profiles: [], active: "work"), "personal",
                       "kept until the list has loaded")
    }

    func testSiriTakesTheHandsFreeProfileOnlyWhenTheShortcutNamesNone() {
        let siri = PendingVoiceIntent(profile: nil, startsFreshConversation: true, source: .siri)
        XCTAssertEqual(AppState.applyingHandsFreeProfile("personal", to: siri).profile, "personal")
        XCTAssertNil(AppState.applyingHandsFreeProfile(nil, to: siri).profile, "none picked: the iPhone's, as before")
        let named = PendingVoiceIntent(profile: "work", startsFreshConversation: true, source: .siri)
        XCTAssertEqual(AppState.applyingHandsFreeProfile("personal", to: named).profile, "work", "a named profile wins")
        let composer = PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .composer)
        XCTAssertNil(AppState.applyingHandsFreeProfile("personal", to: composer).profile, "a start on the iPhone's screen is left alone")
    }

    func testAWatchCallStartsOnTheHandsFreeProfileAndAnAnsweredOneOnItsCallers() {
        let profiles = ["default", "work", "Personal"]
        func profile(answers: Bool, caller: String? = nil, onActive: Bool = true) -> String {
            AppState.watchCallProfile(answers: answers, callerProfile: caller, callerOnActiveDashboard: onActive,
                                      handsFree: "Personal", active: "work", profiles: profiles)
        }
        XCTAssertEqual(profile(answers: false), "Personal")
        XCTAssertEqual(profile(answers: true, caller: "default"), "default", "the profile that called")
        XCTAssertEqual(profile(answers: true, caller: "PERSONAL"), "Personal", "in the dashboard's spelling")
        XCTAssertEqual(profile(answers: true, caller: nil), "work", "a push naming none is the iPhone's")
        XCTAssertEqual(profile(answers: true, caller: "default", onActive: false), "work", "another dashboard's caller")
    }

    func testABotTappedOnTheWatchStartsItsCallOnThatBot() {
        let profiles = ["default", "work", "Personal"]
        XCTAssertEqual(AppState.watchChosenProfile("personal", profiles: profiles), "Personal", "the dashboard's spelling")
        XCTAssertNil(AppState.watchChosenProfile("gone", profiles: profiles), "a bot the dashboard dropped: the hands-free profile")
        XCTAssertNil(AppState.watchChosenProfile(nil, profiles: profiles))
        XCTAssertNil(AppState.watchChosenProfile("  ", profiles: profiles))
        XCTAssertEqual(AppState.watchChosenProfile("work", profiles: []), "work", "kept until the list has loaded")
        let chosen = AppState.watchChosenProfile("default", profiles: profiles)
        XCTAssertEqual(AppState.watchCallProfile(answers: false, callerProfile: nil, callerOnActiveDashboard: false,
                                                 handsFree: chosen ?? "Personal", active: "work", profiles: profiles),
                       "default")
    }

    func testTheWatchListsTheBotsWithTheHandsFreeOneFirst() {
        XCTAssertEqual(AppState.watchAgentOrder(profiles: ["default", "work", "Personal"], first: "personal"),
                       ["Personal", "default", "work"])
        XCTAssertEqual(AppState.watchAgentOrder(profiles: ["default", "work"], first: "gone"), ["default", "work"])
    }

    func testTheWatchsBotPicturesStayWithinTheContextsBudget() {
        let agents = [
            WatchPhoneContext.WatchAgent(profile: "a", name: "A", picture: Data(count: 30)),
            WatchPhoneContext.WatchAgent(profile: "b", name: "B", picture: Data(count: 30)),
            WatchPhoneContext.WatchAgent(profile: "c", name: "C"),
            WatchPhoneContext.WatchAgent(profile: "d", name: "D", picture: Data(count: 10)),
        ]
        let kept = AppState.watchAgentsWithinBudget(agents, budget: 45)
        XCTAssertEqual(kept.map { $0.picture?.count }, [30, nil, nil, 10], "in list order, the rest show their initial")
        XCTAssertEqual(kept.map(\.name), ["A", "B", "C", "D"])
    }

    func testTheWatchsBotPictureIsASmallSquare() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-agent-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
        }
        try XCTUnwrap(wide.pngData()).write(to: url)
        let data = try XCTUnwrap(AppState.watchAgentPicture(at: url))
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.size.width * image.scale, CGFloat(WatchPhoneContext.WatchAgent.pictureSide))
        XCTAssertEqual(image.size.height * image.scale, CGFloat(WatchPhoneContext.WatchAgent.pictureSide))
        XCTAssertLessThan(data.count, 8_000)
        XCTAssertNil(AppState.watchAgentPicture(at: url.deletingLastPathComponent().appendingPathComponent("missing.png")))
    }

    func testTheWatchsBotsSurviveTheContextAndAnOlderOneHasNone() throws {
        var context = WatchPhoneContext(voices: [:], callsRing: false)
        XCTAssertNil(WatchPhoneContext.decode(context.encoded())?.agents)
        context.agents = [.init(profile: "work", name: "Yelan", picture: Data([1, 2, 3])), .init(profile: "default", name: "Hermes")]
        XCTAssertEqual(WatchPhoneContext.decode(context.encoded())?.agents, context.agents)
    }

    func testASwitchOnTheIPhoneEndsAWatchCallOnAnotherProfile() {
        let call = WatchDirectConnection(profile: "personal", dashboard: "d1", phoneProfile: "work")
        XCTAssertTrue(AppState.watchConnection(call, isCurrentOn: "d1", phoneProfile: "work"))
        XCTAssertFalse(AppState.watchConnection(call, isCurrentOn: "d1", phoneProfile: "personal"),
                       "the iPhone's switch resets the jobs it runs for the call")
        XCTAssertFalse(AppState.watchConnection(call, isCurrentOn: "d2", phoneProfile: "work"))
        let stored = WatchDirectConnection(profile: "work", dashboard: "d1")
        XCTAssertTrue(AppState.watchConnection(stored, isCurrentOn: "d1", phoneProfile: "work"),
                      "a call stored before calls had their own profile")
    }

    func testTheWatchListsOtherDashboardsBotsAfterTheHandsFreeOne() {
        let far = UUID()
        let choices = [
            AppState.WatchAgentChoice(profile: "atlas", dashboardID: far),
            AppState.WatchAgentChoice(profile: "default", dashboardID: nil),
            AppState.WatchAgentChoice(profile: "Personal", dashboardID: far),
            AppState.WatchAgentChoice(profile: "Personal", dashboardID: nil),
        ]
        XCTAssertEqual(AppState.watchAgentOrder(choices, first: "personal").map(\.profile), ["Personal", "atlas", "default", "Personal"])
        XCTAssertNil(AppState.watchAgentOrder(choices, first: "personal").first?.dashboardID,
                     "the hands-free profile is the dashboard on screen's, not a far bot's of the same name")
        XCTAssertEqual(AppState.watchAgentOrder(choices, first: "gone"), choices)
    }

    func testAWatchStartNamesAFarBotByItsDashboard() {
        let far = UUID()
        let named = WatchDirectBroker.chosenBot(ConduitProfileEntity.farID(profile: "atlas", dashboardID: far))
        XCTAssertEqual(named.profile, "atlas")
        XCTAssertEqual(named.dashboardID, far)
        XCTAssertEqual(WatchDirectBroker.chosenBot("work").profile, "work")
        XCTAssertNil(WatchDirectBroker.chosenBot("work").dashboardID)
        XCTAssertNil(WatchDirectBroker.chosenBot(nil).profile, "the hands-free profile")
        XCTAssertNil(WatchDirectBroker.chosenBot("a@b").dashboardID, "an @ not followed by a dashboard id is part of the name")
    }

    func testAFarWatchCallEndsWithASwitchOnTheIPhoneAndKnowsItsDashboard() throws {
        let far = UUID()
        let call = WatchDirectConnection(profile: "atlas", dashboard: far.uuidString, phoneProfile: "work", phoneDashboard: "d1")
        XCTAssertEqual(call.farDashboardID, far)
        XCTAssertTrue(AppState.watchConnection(call, isCurrentOn: "d1", phoneProfile: "work"),
                      "the iPhone stays on its own dashboard while the call runs on the far one")
        XCTAssertFalse(AppState.watchConnection(call, isCurrentOn: far.uuidString, phoneProfile: "work"))
        XCTAssertFalse(AppState.watchConnection(call, isCurrentOn: "d1", phoneProfile: "personal"))
        XCTAssertNil(WatchDirectConnection(profile: "work", dashboard: "d1").farDashboardID)
        XCTAssertNil(WatchDirectConnection(profile: "work", dashboard: "d1", phoneDashboard: "d1").farDashboardID)
        // Kept across a restart, and an older ledger's call is the iPhone's.
        let stored = try JSONDecoder().decode(WatchDirectConnection.self, from: JSONEncoder().encode(call))
        XCTAssertEqual(stored, call)
        let older = try JSONDecoder().decode(WatchDirectConnection.self, from: Data(#"{"profile":"work","dashboard":"d1"}"#.utf8))
        XCTAssertNil(older.farDashboardID)
    }

    func testAFarWatchCallStartsNoJobsOnTheIPhone() async {
        let fake = FakeVoiceJobBackend()
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base, callProfile: "atlas")
        watch.refusesPhoneJobs = WatchCallJobSupervisor.farCallPhoneJobRefusal
        let reply = await watch.startJob(instructions: "add milk to the shopping list", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(reply, WatchCallJobSupervisor.farCallPhoneJobRefusal)
        XCTAssertTrue(fake.createdProfiles.isEmpty, "the iPhone's jobs are the dashboard on screen's")
        // Nor sees, cancels or redirects the iPhone's own.
        _ = await base.startJob(instructions: "the screen's job")
        XCTAssertFalse(base.jobs.isEmpty)
        XCTAssertTrue(watch.jobs.isEmpty)
        XCTAssertTrue(watch.listedJobs.isEmpty)
        XCTAssertEqual(watch.statusSummary(), WatchCallJobSupervisor.farCallNoPhoneJobs)
        let cancelledAll = await watch.cancelAll()
        XCTAssertEqual(cancelledAll, WatchCallJobSupervisor.farCallNoPhoneJobs)
        let jobID = base.jobs[0].id
        let cancelled = await watch.cancel(jobID: jobID)
        XCTAssertNil(cancelled)
        let followedUp = await watch.followUp(jobID: jobID, words: "stop", kind: nil)
        XCTAssertEqual(followedUp, .failed(WatchCallJobSupervisor.farCallNoPhoneJobs))
        XCTAssertNil(watch.backgroundJob(numbered: 1))
        XCTAssertTrue(base.jobs[0].status.isActive, "the iPhone's job runs on")
    }

    func testAFarWatchCallsPrepareLeavesTheWatchsVoicesAndContextAlone() {
        let suite = "watch-far-prepare-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let far = UUID()
        let connection = HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "far")
        let kept = KeptDashboardRuntime(client: HermesClient(connection: connection, profile: "default"),
                                        bridge: DashboardTicketBridge(baseURL: connection.baseUrl, dashboardID: far),
                                        connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[far] = kept
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[far] = nil }
        // From no voices noted, so a note that got through would show.
        let saved = PushNotificationService.shared.watchCallVoices
        addTeardownBlock { @MainActor in PushNotificationService.shared.updateWatchCallVoices(saved) }
        PushNotificationService.shared.updateWatchCallVoices(WatchCallVoices())
        let context = WatchVoiceLink.shared.context
        let notificationsDashboard = NotificationSharedSettings.activeDashboardID
        appState.act(onRuntime: kept.runtime) {
            XCTAssertEqual(appState.activeDashboardID, far)
            appState.noteWatchCallVoice(.geminiLive, ready: true, profile: appState.handsFreeProfile)
        }
        XCTAssertEqual(PushNotificationService.shared.watchCallVoices, WatchCallVoices(),
                       "a far call's voices are its dashboard's, not the Watch's")
        XCTAssertEqual(WatchVoiceLink.shared.context, context, "nothing shared to the Watch from the far scope")
        XCTAssertEqual(NotificationSharedSettings.activeDashboardID, notificationsDashboard)
        // On screen, the same note goes through.
        appState.noteWatchCallVoice(.geminiLive, ready: true, profile: appState.handsFreeProfile)
        XCTAssertNotEqual(PushNotificationService.shared.watchCallVoices, WatchCallVoices())
    }

    func testAWatchCallsGrantsAreRevokedOnItsOwnDashboard() {
        let screen = UUID(), far = UUID()
        XCTAssertEqual(WatchDirectBroker.revokeRoute(farKept: true, callDashboard: far.uuidString, onScreen: screen), .far)
        XCTAssertEqual(WatchDirectBroker.revokeRoute(farKept: false, callDashboard: far.uuidString, onScreen: far), .onScreen,
                       "after a switch to the far call's dashboard, through the one on screen")
        XCTAssertEqual(WatchDirectBroker.revokeRoute(farKept: false, callDashboard: far.uuidString, onScreen: screen), .none,
                       "a far dashboard gone: its grants expire")
        XCTAssertEqual(WatchDirectBroker.revokeRoute(farKept: false, callDashboard: screen.uuidString, onScreen: screen), .onScreen)
        XCTAssertEqual(WatchDirectBroker.revokeRoute(farKept: false, callDashboard: "-", onScreen: nil), .onScreen,
                       "a call begun with no dashboard saved, still none")
    }

    func testAWatchStartAskedAgainJoinsTheOneUnderWayEvenAfterANewerCall() {
        var starts = WatchDirectBroker.StartLedger()
        let first = starts.begin(1)
        XCTAssertFalse(first.joined)
        XCTAssertTrue(starts.owns(first.epoch))
        XCTAssertEqual(starts.begin(1).epoch, first.epoch, "asked again while preparing: the same start")

        let newer = starts.begin(2)
        XCTAssertNotEqual(newer.epoch, first.epoch)
        XCTAssertFalse(starts.owns(first.epoch), "a newer call's start is the latest")
        starts.finish(2, epoch: newer.epoch)

        let retry = starts.begin(1)
        XCTAssertTrue(retry.joined, "call 1 asked again after the newer call ended: it joins, never a second prepare")
        XCTAssertEqual(retry.epoch, first.epoch)
        XCTAssertFalse(starts.owns(first.epoch), "and a far start of it waiting for its dashboard doesn't go on")

        starts.finish(1, epoch: first.epoch)
        starts.finish(1, epoch: first.epoch)
        XCTAssertTrue(starts.inFlight.isEmpty)
        XCTAssertFalse(starts.begin(1).joined, "once it's answered, the same id starts afresh")
    }

    func testAStaleWatchStartsEndLeavesTheNewerOne() {
        var starts = WatchDirectBroker.StartLedger()
        let first = starts.begin(1)
        let newer = starts.begin(2)
        starts.finish(1, epoch: first.epoch)
        XCTAssertTrue(starts.owns(newer.epoch))
        XCTAssertEqual(starts.inFlight, [2: newer.epoch])
    }

    func testAFarWatchCallsDashboardGoesWhenItEndsWithConduitOffScreen() {
        let suite = "watch-far-end-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let far = UUID()
        let connection = HermesConnection(baseUrl: "https://127.0.0.9:1", ticket: "far")
        func keep() {
            appState.keptDashboardRuntimes[far] = KeptDashboardRuntime(
                client: HermesClient(connection: connection, profile: "default"),
                bridge: DashboardTicketBridge(baseURL: connection.baseUrl, dashboardID: far),
                connection: connection, keptAt: Date())
        }
        addTeardownBlock { @MainActor in appState.keptDashboardRuntimes[far] = nil }
        keep()
        appState.watchFarCallEnded(far)
        XCTAssertNotNil(appState.keptDashboardRuntimes[far], "on screen, the group's connections stay")
        appState.isSceneActive = false
        appState.farCallStartsInFlight[far] = 1
        appState.watchFarCallEnded(far)
        XCTAssertNotNil(appState.keptDashboardRuntimes[far], "a start still under way holds it")
        // Released from inside the far call's own scope, a new start there
        // still holds it.
        appState.act(onRuntime: appState.keptDashboardRuntimes[far]!.runtime) { appState.watchFarCallEnded(far) }
        XCTAssertNotNil(appState.keptDashboardRuntimes[far], "held, whatever scope the release runs in")
        appState.farCallStartsInFlight[far] = nil
        appState.watchFarCallEnded(far)
        XCTAssertNil(appState.keptDashboardRuntimes[far], "off screen past the grace, it goes with the call")
    }

    func testAFarBotKeepsItsDashboardsNameOnTheWatch() {
        var context = WatchPhoneContext(voices: [:], callsRing: false)
        context.agents = [.init(profile: "atlas@\(UUID().uuidString)", name: "Atlas", place: "Lab"), .init(profile: "default", name: "Hermes")]
        let read = WatchPhoneContext.decode(context.encoded())?.agents
        XCTAssertEqual(read, context.agents)
        XCTAssertEqual(read?.map(\.place), ["Lab", nil])
    }

    func testAWatchCallOnAnotherProfileRunsItsJobsAndItsChatThere() async {
        let fake = FakeVoiceJobBackend()
        fake.profileTargets["personal"] = .other("personal")
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base, callProfile: "personal")

        _ = await watch.startJob(instructions: "add milk to the shopping list", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.createdProfiles, ["personal"], "the call's profile, not the iPhone's")
        XCTAssertEqual(fake.createdCallsModel, [true], "on that profile's voice-job model")
        XCTAssertEqual(watch.callChat?.runtimeSessionID, "rt-1")
        XCTAssertEqual(watch.callChat?.profile, "personal")

        _ = await watch.startJob(instructions: "and eggs", profile: nil, joinsCall: true, onJobCreated: nil)
        XCTAssertEqual(fake.created, 1, "the next request goes to the same chat")
        XCTAssertEqual(base.jobs.last?.profile, "personal")
        base.observe(.messageComplete(sessionId: "rt-1", messageId: nil, content: "Added.", reasoning: nil))
        guard await waitForHandsFree({ fake.submissions.count == 2 }) else { return }
        XCTAssertEqual(fake.submissions.last?.0, "rt-1")
    }

    func testAWatchCallOnAnotherProfileStillSendsNamedWorkWhereItWasNamed() async {
        let fake = FakeVoiceJobBackend()
        fake.profileTargets["personal"] = .other("personal")
        fake.profileTargets["work"] = .active
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base, callProfile: "personal")

        _ = await watch.startJob(instructions: "check my calendar", profile: "work", joinsCall: false, onJobCreated: nil)
        XCTAssertEqual(fake.createdProfiles, [nil], "work is the profile the iPhone is on")
        XCTAssertEqual(fake.createdCallsModel, [false])
        XCTAssertNil(watch.callChat, "work kept apart doesn't become the call's chat")
    }

    func testAWatchCallsJobsNamingTheCallsProfileCountAsItsOwn() {
        let base = VoiceBackgroundJobSupervisor(backend: FakeVoiceJobBackend().backend)
        let onPhone = WatchCallJobSupervisor(base)
        XCTAssertTrue(onPhone.isCallsProfile(nil))
        XCTAssertFalse(onPhone.isCallsProfile("personal"))
        let elsewhere = WatchCallJobSupervisor(base, callProfile: "Personal")
        XCTAssertTrue(elsewhere.isCallsProfile("personal"))
        XCTAssertFalse(elsewhere.isCallsProfile(nil))
    }

    func testOnlyTheWatchCallsOwnJobsTakeItsVoiceJobModel() async {
        let fake = FakeVoiceJobBackend()
        fake.profileTargets["personal"] = .other("personal")
        fake.profileTargets["work"] = .other("work")
        let base = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base, callProfile: "personal")

        _ = await watch.startJob(instructions: "check my calendar", profile: "work", joinsCall: false, onJobCreated: nil)
        // The iPhone's own call naming the Watch call's profile.
        _ = await base.startJob(instructions: "add milk", profile: "personal")
        XCTAssertEqual(fake.createdProfiles, ["work", "personal"])
        XCTAssertEqual(fake.createdCallsModel, [false, false], "named work, and the iPhone's calls, run on the profile's own model")
    }

    func testAWatchCallOnAnotherProfileFindsAndReadsThatProfilesChats() async {
        let fake = FakeVoiceJobBackend()
        var backend = fake.backend
        let log = HandsFreeChatLog()
        backend.searchChats = { _, profile in
            log.searched.append(profile)
            return [VoiceChatMatch(sessionID: "s-1", title: "Router", snippet: "", lastActive: nil)]
        }
        backend.readChat = { _, profile in
            log.read.append(profile)
            return VoiceResumeContext(summary: "About the router.", recent: [])
        }
        let base = VoiceBackgroundJobSupervisor(backend: backend, pollInterval: .seconds(3_600), threadWaitInterval: .milliseconds(5))
        let watch = WatchCallJobSupervisor(base, callProfile: "personal")

        _ = await watch.findChats(query: "router", retryingWords: false)
        _ = await watch.readFoundChat("1")
        _ = await base.findChats(query: "router", retryingWords: false)
        _ = await base.readFoundChat("1")
        XCTAssertEqual(log.searched, ["personal", nil], "the iPhone's own call searches the profile it is on")
        XCTAssertEqual(log.read, ["personal", nil])
    }

    func testTheHandsFreeChoiceIsSavedPerDashboard() {
        let suite = "HandsFreeProfileTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = UUID(), office = UUID()
        XCTAssertNil(AppState.handsFreeProfileChoice(in: defaults, dashboard: home))
        XCTAssertTrue(AppState.storeHandsFreeProfileChoice("  personal ", in: defaults, dashboard: home))
        XCTAssertEqual(AppState.handsFreeProfileChoice(in: defaults, dashboard: home), "personal")
        XCTAssertNil(AppState.handsFreeProfileChoice(in: defaults, dashboard: office), "another server keeps its own")
        XCTAssertFalse(AppState.storeHandsFreeProfileChoice("personal", in: defaults, dashboard: home), "unchanged")
        XCTAssertTrue(AppState.storeHandsFreeProfileChoice(" ", in: defaults, dashboard: home))
        XCTAssertNil(AppState.handsFreeProfileChoice(in: defaults, dashboard: home), "blank follows the iPhone again")
    }

    func testTheWatchsProfileNamesTreatTheCallsProfileAsItsOwn() {
        let suite = "HandsFreeProfileTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.profiles = ["default", "personal"]
        let onPhone = appState.watchJobProfileNames()
        XCTAssertTrue(onPhone.contains { $0.profile == nil && $0.names == ["default"] })
        XCTAssertTrue(onPhone.contains { $0.profile == "personal" && $0.names == ["personal"] })
        let elsewhere = appState.watchJobProfileNames(callProfile: "personal")
        XCTAssertTrue(elsewhere.contains { $0.profile == nil && $0.names == ["personal"] }, "the call's own profile")
        XCTAssertTrue(elsewhere.contains { $0.profile == "default" && $0.names == ["default"] }, "the iPhone's own is named like any other")
    }

    private func waitForHandsFree(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if condition() { return true }
        XCTFail("Timed out waiting for the condition", file: file, line: line)
        return false
    }
}

private final class HandsFreeChatLog {
    var searched: [String?] = []
    var read: [String?] = []
}
