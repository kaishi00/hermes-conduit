import Foundation

/// A live call keeps its dashboard (no-switch stage 2, calls and voice). A
/// combined dashboard switched away from stays connected in its own runtime
/// (`runtime(for:)`), so a live call on the phone (Gemini, Qwen, GPT-Live,
/// Grok, Local Live) goes on through it while another dashboard shows: its
/// requests, its host routes, its settings and its jobs' ledger are that
/// runtime's, never the screen's. Classic voice (a call from Hermes answered
/// in it too), CarPlay and the Watch still end with the switch, which asks
/// first, as they do for a profile switch.
extension AppState {
    /// The dashboard voice runs on: the live call's own while one is up, or
    /// while a call that ended off it hands its jobs back, else the
    /// dashboard on screen.
    var voiceCallDashboardID: UUID? {
        if isLiveCallUp, let liveCallDashboardID { return liveCallDashboardID }
        if callProfileHandingBack != nil, let callDashboardHandingBack { return callDashboardHandingBack }
        return activeDashboardID
    }

    /// The dashboard the call supervisor's chats are on: the call's own as
    /// `voiceCallDashboardID` has it, else the one on screen, whatever
    /// dashboard's work runs in scope (a far chat's delete reads this from
    /// that dashboard's scope, and the call isn't there).
    var callChatsDashboardID: UUID? {
        if isLiveCallUp, let liveCallDashboardID { return liveCallDashboardID }
        if callProfileHandingBack != nil, let callDashboardHandingBack { return callDashboardHandingBack }
        return dashboardIDOnScreen
    }

    /// Hermes deleted the chat `sessionIDs` name on `dashboardID`: a call
    /// in it there goes on in a new chat (issue 1797). A call on another
    /// combined dashboard, in a chat that shares one of the ids, keeps its
    /// chat (issue 3147). One Hermes saved twice lists the same chat on
    /// both, so a delete on either counts as on the call's.
    func noteCallChatDeleted(_ sessionIDs: Set<String>, dashboardID: UUID?) {
        var deletedOn = dashboardID
        if let call = callChatsDashboardID, combinedHermesTwins(of: dashboardID).contains(call) { deletedOn = call }
        voiceBackgroundJobSupervisor.noteChatDeleted(sessionIDs, dashboard: Self.dashboardPreferenceBucket(deletedOn))
    }

    /// The call's dashboard when it isn't the one on screen: its requests go
    /// through that dashboard's runtime. Nil while they're the same, or
    /// with no live call.
    var callDashboardOffScreen: UUID? {
        guard let id = voiceCallDashboardID, id != activeDashboardID else { return nil }
        return id
    }

    /// The runtime a call off its dashboard goes on through; nil once that
    /// dashboard's connection has gone (its requests then fail as a dropped
    /// connection's do), or with the call on screen.
    var callRuntimeOffScreen: DashboardRuntime? {
        callDashboardOffScreen.flatMap { runtime(for: $0) }
    }

    /// The bridge the call's host routes go through: its own dashboard's.
    /// The screen's while the call is on it, or with no call.
    var callBridge: DashboardTicketBridge? {
        callDashboardOffScreen == nil ? dashboardTicketBridge : callRuntimeOffScreen?.dashboardTicketBridge
    }

    /// The call's dashboard's connection, as `callBridge`.
    var callConnection: HermesConnection? {
        callDashboardOffScreen == nil ? connection : callRuntimeOffScreen?.connection
    }

    /// Whether the call's dashboard is connected, as `callBridge`.
    var callIsConnected: Bool {
        callDashboardOffScreen == nil ? isConnected : callRuntimeOffScreen?.client?.isConnected == true
    }

    /// The client of a call off its dashboard: that dashboard's runtime's,
    /// with no wait for the screen's connection (it isn't the call's).
    /// Throws as a dropped connection does once that connection has gone.
    func clientOfCallOffScreen() throws -> HermesClient? {
        guard callDashboardOffScreen != nil else { return nil }
        guard let client = callRuntimeOffScreen?.client, client.isConnected else { throw HermesError.notConnected }
        return client
    }

    /// Runs `body` with AppState's forwarders reading the call's own
    /// dashboard's runtime (its connection, its plugin report), or as it is
    /// with the call on screen. A call off its dashboard whose connection
    /// has dropped (before a quiet sign-in keeps it again) reads an empty
    /// runtime: no connection and no plugin report, never the screen's.
    /// A fresh one each time, so nothing `body` writes into it outlives the
    /// call (issue 3045). Synchronous, as `act(onRuntime:)`: only what
    /// `body` does before it returns is on the call's runtime. A Task it
    /// starts keeps the scope it was made in (`RuntimeScope` is task-local):
    /// off its dashboard, its reads and writes go on to that runtime, the
    /// throwaway empty one included, not the one current when it runs. So
    /// work that must reach the call's runtime is done in `body` itself
    /// (#3143).
    func onCallRuntime<T>(_ body: () throws -> T) rethrows -> T {
        guard callDashboardOffScreen != nil else { return try body() }
        return try act(onRuntime: callRuntimeOffScreen ?? DashboardRuntime(), body)
    }

    /// A profile's voice settings as the call reads them: kept per host,
    /// so a call off its dashboard reads its own host's (by its address,
    /// connected or not), not the screen's.
    func loadCallVoicePreferences(profile: String) -> VoiceProfilePreferences {
        guard let id = callDashboardOffScreen else { return loadVoiceProfilePreferences(profile: profile) }
        let gateway = callRuntimeOffScreen?.connection?.baseUrl
            ?? savedDashboardRegistry.dashboard(with: id)?.normalizedURL
        return loadVoiceProfilePreferences(profile: profile, gateway: gateway)
    }

    /// Whether a switch to dashboard `target` leaves the running call going:
    /// a live call on the phone that would go on across a profile switch
    /// (shown or minimised, one Hermes placed once its voice has opened),
    /// with its dashboard and the target in the combined group, so its
    /// runtime stays connected while the target shows (or is the target,
    /// switched back to). Every other call ends with the switch: Classic
    /// voice, CarPlay, the Watch, a call from Hermes still ringing or
    /// opening its voice, and any call across a dashboard outside the group.
    func callSurvivesDashboardSwitch(to target: UUID?) -> Bool {
        guard liveCallGoesOnWithoutTheScreen,
              let callDashboard = liveCallDashboardID, let target,
              isInCombinedGroup(callDashboard), isInCombinedGroup(target),
              // Its address edited since: its connection is to the old one,
              // and the switch lets it go.
              savedDashboardRegistry.dashboard(with: callDashboard)?.pendingURL == nil
        else { return false }
        // Back to its own dashboard: the call goes on there whether its
        // kept socket is open or dropped meanwhile (the switch signs in
        // again, and its requests wait for it as on any reconnect).
        if target == callDashboard { return true }
        // Away from it, its connection must stay to carry it.
        return runtime(for: callDashboard)?.client?.isConnected == true
    }

    /// A live call on the phone that needs no particular screen: shown or
    /// minimised, one Hermes placed once its voice has opened. Classic
    /// voice, CarPlay, the Watch and a ringing call from Hermes don't.
    var liveCallGoesOnWithoutTheScreen: Bool {
        guard isLiveCallUp, let liveCallProfile, !liveCallProfile.isEmpty,
              !showVoiceSheet, !voiceConversationController.hasLiveVoiceSession,
              !isCarPlayVoiceSurfaceActive, !isWatchVoiceCallActive,
              pendingHermesCall == nil, hermesCallOpenTask == nil
        else { return false }
        return true
    }

    /// A call runs that a switch to dashboard `target` would end.
    func isCallEndingDashboardSwitch(to target: UUID?) -> Bool {
        isVoiceCallInProgress && !callSurvivesDashboardSwitch(to: target)
    }

    /// Whether this dashboard's connection holds the running call, so it's
    /// kept through what would let a kept connection go on its own (the
    /// background grace, the cap): the audio keeps Conduit running.
    /// A call still starting there counts from its first step (issue 3164):
    /// CarPlay's far starts begin the call well before any engine is up.
    /// A Watch call to one of its bots holds it too (Eric picked "call in
    /// place, no switch", 2026-11-29).
    func liveCallHolds(dashboard id: UUID) -> Bool {
        ((isLiveCallUp && liveCallDashboardID == id) || farCallStartHolds(dashboard: id) || watchCallFarDashboardID == id)
            && id != activeDashboardID
    }

    /// Whether a call is being started on this dashboard with no switch and
    /// isn't up yet: nothing can carry it, so its connection isn't let go
    /// or handed to another profile under it.
    func farCallStartHolds(dashboard id: UUID) -> Bool {
        (farCallStartsInFlight[id] ?? 0) > 0 && !(isLiveCallUp && liveCallDashboardID == id)
    }

    /// Whether CarPlay's Chats read keeps this dashboard connected now
    /// (`farChatReadsInFlight`): it isn't let go off screen or for the cap,
    /// but, unlike a start, hands its socket to whichever profile asks.
    func farChatReadHolds(dashboard id: UUID) -> Bool {
        (farChatReadsInFlight[id] ?? 0) > 0 && id != dashboardIDOnScreen
    }

    /// The call's dashboard dropped by itself (the network, the server)
    /// while the call was still starting there: no engine is up to go on
    /// and be signed in again for, so what the start began ends, and the
    /// start fails as on a dropped connection.
    /// Whether it ended one.
    @discardableResult
    func endLiveCallStartLosingItsDashboard(_ id: UUID) -> Bool {
        guard farCallStartHolds(dashboard: id), liveCallDashboardID == id else { return false }
        endEveryLiveCall()
        return true
    }

    /// The call's dashboard was let go (signed out, removed, left the
    /// group): nothing carries the call any more, so it ends and hands its
    /// jobs back, as a dashboard switch outside the group ends it.
    func endLiveCallLosingItsDashboard(_ id: UUID) {
        // A Watch call to one of its bots ends with it.
        if watchCallFarDashboardID == id { WatchVoiceLink.shared.direct.connectionRetiring(in: self) }
        guard liveCallHolds(dashboard: id) else { return }
        // Each stop's hang-up hands the call's jobs back (callEndedOffItsProfile).
        endEveryLiveCall()
    }

    // MARK: - A call started on another dashboard

    /// Runs `body`, a call's start, on another combined dashboard's runtime
    /// with no switch: its kept connection handed to `profile`
    /// (`keptRuntime(_:on:)`), so the start reads that dashboard's voice
    /// settings, plugin and connection, and the call it begins
    /// (`beginVoiceCallRecording`) holds that dashboard and profile from
    /// then on, as one that went on across a switch does. Across awaits, so
    /// CarPlay's async starts fit too. Nil when it can't: the dashboard on
    /// screen (start as usual), not in the combined group or not kept
    /// connected, an edited address, or a socket that can't be handed on;
    /// the caller then switches first, as before. One far start on a
    /// dashboard at a time: a second on another profile re-profiles the
    /// runtime the first is awaiting on, so a surface that can overlap
    /// starts serializes them.
    func onFarCallDashboard<T>(_ dashboardID: UUID, profile: String, _ body: () async -> T) async -> T? {
        guard let runtime = farCallRuntime(dashboardID, profile: profile) else { return nil }
        // Held from here to the start's end (issue 3164).
        farCallStartsInFlight[dashboardID, default: 0] += 1
        defer { farCallStartEnded(dashboardID) }
        return await actAcrossAwaits(onRuntime: runtime, body)
    }

    /// A far start on this dashboard ran to its end. With the last one, a
    /// far chat's resume the start held off goes ahead: its dashboard
    /// signed in again under the start, on another profile than the chat's,
    /// and the socket couldn't be handed to the chat's then.
    func farCallStartEnded(_ dashboardID: UUID) {
        let left = (farCallStartsInFlight[dashboardID] ?? 1) - 1
        farCallStartsInFlight[dashboardID] = left > 0 ? left : nil
        // The resume clears what it owes once it goes ahead: refused again
        // (a frame still going out), it stays owed.
        guard left <= 0, farChatResumeOwedAfterCallStart == dashboardID else { return }
        resumeFarChatAfterReconnect(dashboardID)
    }

    /// Starts the phone's live call to `profile` on another combined
    /// dashboard, with no switch, in that profile's voice mode on that
    /// dashboard. A live call already running ends first (one audio
    /// session), as a start on another profile replaces it. False when
    /// it can't start there: as `onFarCallDashboard`, or the profile's
    /// mode there is Classic voice, which talks through the chat on screen,
    /// or Classic voice, CarPlay, the Watch or a call from Hermes still
    /// ringing or opening its voice is on the line; the caller then
    /// switches first, as before. Those refusals leave the running call and
    /// that dashboard's kept connection as they were. One false comes after
    /// the replaced call has ended: its kept socket went with it, so the
    /// caller's switch starts the call from nothing on the line.
    @discardableResult
    func openLiveCallOnFarDashboard(_ dashboardID: UUID, profile: String, attachingTo thread: VoiceThreadTarget? = nil) -> Bool {
        let profile = Self.farCallProfile(profile)
        // The mode is read by the dashboard's address before its socket is
        // handed to `profile`, so a Classic voice refusal doesn't re-profile
        // the kept connection or empty the chats it kept.
        guard !showVoiceSheet, !voiceConversationController.hasLiveVoiceSession,
              !isCarPlayVoiceSurfaceActive, !isWatchVoiceCallActive,
              pendingHermesCall == nil, hermesCallOpenTask == nil,
              let gateway = farCallGateway(dashboardID),
              let engine = configuredLiveVoiceEngine(profile: profile, gateway: gateway),
              farCallRuntime(dashboardID, profile: profile) != nil
        else { return false }
        if isLiveCallUp { endEveryLiveCall() }
        // The kept socket may have gone with the call it carried.
        guard let runtime = farCallRuntime(dashboardID, profile: profile) else { return false }
        return act(onRuntime: runtime) {
            switch engine {
            case .geminiLive: return openGeminiLiveConversation(attachingTo: thread)
            case .qwenLive: return openQwenLiveConversation(attachingTo: thread)
            case .gptLive: return openGPTLiveConversation(attachingTo: thread)
            case .grokLive: return openGrokLiveConversation(attachingTo: thread)
            case .localLive: return openLocalLiveConversation(attachingTo: thread)
            }
        }
    }

    /// Whether a live call to `profile` can start on another combined
    /// dashboard with no switch: kept connected there and set to a live
    /// mode on that dashboard. Reads the mode by its address, so asking
    /// hands nothing over. CarPlay's agent list asks it at the pick.
    /// `reaching`: also one not kept now that Conduit can sign in quietly
    /// for the call (`farCallReachableGateway`), as `onFarCallDashboardReaching`
    /// starts it.
    func canStartLiveCallOnFarDashboard(_ dashboardID: UUID, profile: String, reaching: Bool = false) -> Bool {
        guard let gateway = farCallGateway(dashboardID) ?? (reaching ? farCallReachableGateway(dashboardID) : nil) else { return false }
        return configuredLiveVoiceEngine(profile: Self.farCallProfile(profile), gateway: gateway) != nil
    }

    /// Whether a call from Hermes pushed by another combined dashboard, for
    /// its chat on `profile` there, is answered in place: its chat opens
    /// on that dashboard's runtime with no switch, and its voice starts
    /// there (`answerHermesCall`). Kept connected, and in a live mode there
    /// that says the call's news itself (`hermesCallOpensLive`, read by the
    /// dashboard's address, so asking hands nothing over). Classic voice
    /// talks through the voice of the dashboard on screen, so such a call
    /// switches first, as before.
    func hermesCallAnswersOnFarDashboard(_ dashboardID: UUID, profile: String) -> Bool {
        guard let gateway = farCallGateway(dashboardID) else { return false }
        let profile = Self.farCallProfile(profile)
        guard let engine = configuredLiveVoiceEngine(profile: profile, gateway: gateway) else { return false }
        return engine != .localLive || loadVoiceProfilePreferences(profile: profile, gateway: gateway).localLiveAgent
    }

    /// The voice mode `profile` is set to on another combined dashboard,
    /// read by its address as its Settings > Voice shows it, so asking
    /// hands nothing over; nil where a far start can't run there (not
    /// kept connected, or Classic voice there).
    /// CarPlay's voice list marks it while that agent is picked.
    /// `reaching` as for `canStartLiveCallOnFarDashboard`.
    func voiceModeOnFarDashboard(_ dashboardID: UUID, profile: String, reaching: Bool = false) -> VoiceModeChoice? {
        guard let gateway = farCallGateway(dashboardID) ?? (reaching ? farCallReachableGateway(dashboardID) : nil) else { return nil }
        let profile = Self.farCallProfile(profile)
        // Classic voice there talks through the chat on screen: no far start.
        guard let engine = configuredLiveVoiceEngine(profile: profile, gateway: gateway) else { return nil }
        let preferences = loadVoiceProfilePreferences(profile: profile, gateway: gateway)
        return VoiceModeChoice(engine: engine, localAgent: preferences.localLiveAgent)
    }

    /// A Siri launch or screen question naming another combined
    /// dashboard's profile (`PendingVoiceIntent.dashboardID`). Siri's call
    /// starts there in place, on that dashboard's runtime in its mode there
    /// (`openLiveCallOnFarDashboard`), with no switch; one not kept now
    /// (Conduit in the pocket let it go) is signed in quietly first
    /// (`onFarCallDashboardReaching`). Anything else, or a call that can't
    /// start there (can't be reached, Classic voice there, CarPlay or the
    /// Watch on the line), switches there first as
    /// Chats' strip does, then hands the launch back to the pending store
    /// as one on screen, so the scene routes it afresh once connected: the
    /// route's own task is restarted by the switch's connection change, and
    /// a start on it would run cancelled (issue 1888). A call running ends
    /// with that switch, as a Siri start on another profile replaces it. A
    /// switch that can't be made says so, and a screenshot is kept for when
    /// Hermes is reached, as its other failures keep it. True when this
    /// handled the launch; false when it goes on as usual, on screen.
    func handledVoiceLaunchOnFarDashboard(_ intent: PendingVoiceIntent) async -> Bool {
        guard let dashboardID = intent.dashboardID, dashboardID != activeDashboardID else { return false }
        let profile = Self.farCallProfile(intent.profile ?? "")
        if intent.source == .siri, intent.startsFreshConversation,
           openLiveCallOnFarDashboard(dashboardID, profile: profile) {
            return true
        }
        // A screenshot asked for during a call that the switch would end
        // stays on the dashboard on screen and the call goes on, as one
        // naming another profile here does (A switch during a call). Only a
        // Siri start replaces the call.
        let store = PendingVoiceIntentStore.shared
        let revision = store.revision
        if intent.source == .screenQuestion, isCallEndingDashboardSwitch(to: dashboardID) {
            showCallRefusal(AppLocalization.string("A call is running, so the screenshot is in this profile, not the one the shortcut asked for.", table: .phone))
            var onScreen = intent
            onScreen.dashboardID = nil
            onScreen.profile = nil
            // Hermes here gone: kept for when it's back, as the route keeps one.
            if !(await openScreenQuestion(onScreen)), let request = intent.screenQuestion {
                // A newer launch landed while it opened: settled as any
                // superseded screenshot is, not parked over it (issue 3088).
                if store.revision != revision {
                    settleSupersededScreenQuestion(
                        request, profile: nil,
                        newerScreenQuestionPending: store.peekClaim()?.intent.screenQuestion != nil
                    )
                } else {
                    parkScreenQuestion(request, profile: nil)
                    if !isConnected { errorMessage = PendingVoiceLaunchPolicy.screenQuestionFailureMessage }
                }
            }
            return true
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // A newer launch took over: this one goes quietly, neither
            // switching nor ending a call, and its screenshot is settled
            // as any superseded one is (kept unless a newer one waits).
            // The screenshot was taken on the dashboard in use, so it never
            // carries the other dashboard's profile.
            @MainActor func superseded() -> Bool {
                guard store.revision != revision else { return false }
                if let request = intent.screenQuestion {
                    self.settleSupersededScreenQuestion(
                        request, profile: nil,
                        newerScreenQuestionPending: store.peekClaim()?.intent.screenQuestion != nil
                    )
                }
                return true
            }
            guard !superseded() else { return }
            // Not kept now (Conduit was off screen), but it can sign in
            // quietly and its profile is in a live mode there: Siri's call
            // starts there in place once it's signed in, with no switch.
            if intent.source == .siri, intent.startsFreshConversation, self.farCallGateway(dashboardID) == nil,
               self.canStartLiveCallOnFarDashboard(dashboardID, profile: profile, reaching: true) {
                let started = await self.onFarCallDashboardReaching(dashboardID, profile: profile) {
                    !superseded() && self.openLiveCallOnFarDashboard(dashboardID, profile: profile)
                } ?? false
                if started { return }
                guard !superseded() else { return }
            }
            var switched = false
            if self.savedDashboardRegistry.dashboard(with: dashboardID) != nil {
                switched = await self.switchForCombinedProfile(
                    in: dashboardID, profile: profile, endingTheCall: intent.source == .siri,
                    stillWanted: { store.revision == revision }
                )
            }
            guard !superseded() else { return }
            guard switched, self.activeDashboardID == dashboardID else {
                if let request = intent.screenQuestion {
                    self.parkScreenQuestion(request, profile: nil)
                }
                // A call that started while the profile list was read was
                // refused in its own words ("End the call…"): no generic
                // error over it (issue 3088).
                if intent.source == .siri || !self.isCallEndingDashboardSwitch(to: dashboardID) {
                    self.errorMessage = AppLocalization.string("Conduit could not open the requested voice profile.")
                }
                return
            }
            var onScreen = intent
            onScreen.dashboardID = nil
            store.enqueue(onScreen)
        }
        return true
    }

    /// The kept runtime a call on another combined dashboard starts on.
    /// Whether another combined dashboard is kept connected where a call
    /// could go on through it; reads nothing from the socket. CarPlay's
    /// far agent lists read it for their placeholder and voice marker.
    func farDashboardKeptForCalls(_ dashboardID: UUID) -> Bool {
        farCallGateway(dashboardID) != nil
    }

    private func farCallRuntime(_ dashboardID: UUID, profile: String) -> DashboardRuntime? {
        guard farCallGateway(dashboardID) != nil else { return nil }
        return keptRuntime(dashboardID, on: Self.farCallProfile(profile))
    }

    /// `onFarCallDashboard` for another combined dashboard that isn't kept
    /// now (Conduit off screen let it go after the background grace, as in
    /// the car or from Siri with the iPhone locked): signed in quietly
    /// first, as a Watch call to one of its bots signs it in
    /// (`watchFarRuntimeReaching`, #3528), held by the start from its first
    /// step, and let go after when no call holds it with Conduit still off
    /// screen. One kept already starts as `onFarCallDashboard` does. Nil
    /// when it can't be reached within `timeout`, or can't carry the start:
    /// the caller then switches first, as before.
    func onFarCallDashboardReaching<T>(_ dashboardID: UUID, profile: String,
                                       timeout: Duration = WatchDirectBroker.connectWait,
                                       _ body: () async -> T) async -> T? {
        guard farCallGateway(dashboardID) == nil else { return await onFarCallDashboard(dashboardID, profile: profile, body) }
        guard farCallReachableGateway(dashboardID) != nil else { return nil }
        farCallStartsInFlight[dashboardID, default: 0] += 1
        let reached = await watchFarRuntimeReaching(dashboardID, timeout: timeout) != nil
        // Handed to `onFarCallDashboard`'s own hold with nothing between:
        // still held here, its socket couldn't go to the call's profile.
        farCallStartEnded(dashboardID)
        let result = reached ? await onFarCallDashboard(dashboardID, profile: profile, body) : nil
        watchFarCallEnded(dashboardID)
        return result
    }

    /// CarPlay's read of a far agent's chats, for its Chats tab: through
    /// the dashboard's kept connection, or, where it isn't kept now and can
    /// sign in quietly (as a call to it would, `onFarCallDashboardReaching`),
    /// signed in for the read, kept connected through it (a read's hold,
    /// which never stops a call or chat started meanwhile from taking the
    /// socket to its own profile), and let go after with Conduit off
    /// screen. The list read stays (`keepingLists`), so the tab shows it
    /// rather than "Connecting…" or the last list kept.
    func readFarCallDashboardChats(_ dashboardID: UUID, timeout: Duration = WatchDirectBroker.connectWait) async {
        guard farCallGateway(dashboardID) == nil, farCallReachableGateway(dashboardID) != nil else {
            await readOtherCombinedDashboardsChats(force: true, only: dashboardID, forCar: true)
            return
        }
        farChatReadsInFlight[dashboardID, default: 0] += 1
        if await watchFarRuntimeReaching(dashboardID, timeout: timeout) != nil {
            await readOtherCombinedDashboardsChats(force: true, only: dashboardID, forCar: true)
        }
        let left = (farChatReadsInFlight[dashboardID] ?? 1) - 1
        farChatReadsInFlight[dashboardID] = left > 0 ? left : nil
        watchFarCallEnded(dashboardID)
    }

    /// The address another combined dashboard's voice settings are keyed by
    /// while it isn't kept, as its saved connection names it, where Conduit
    /// can sign it in quietly for a call (`watchCanReachFarDashboard`).
    /// Reads nothing from Hermes. Nil where it's kept (`farCallGateway`),
    /// or can't sign in with nobody there.
    private func farCallReachableGateway(_ dashboardID: UUID) -> String? {
        guard keptDashboardRuntimes[dashboardID] == nil, watchCanReachFarDashboard(dashboardID) else { return nil }
        // A browser sign-in's grant or a password signs in with no saved
        // connection (a refused socket can retire it): the saved address,
        // which the quiet sign-in uses too.
        return KeychainHelper.loadConnection(dashboardID: dashboardID)?.baseUrl
            ?? savedDashboardRegistry.dashboard(with: dashboardID)?.normalizedURL
    }

    /// The address of another combined dashboard a call can start on, as
    /// its voice settings key it; nil where `farCallRuntime` is. Reads
    /// nothing from the socket, so asking hands nothing over.
    private func farCallGateway(_ dashboardID: UUID) -> String? {
        guard dashboardID != dashboardIDOnScreen, isInCombinedGroup(dashboardID),
              savedDashboardRegistry.dashboard(with: dashboardID)?.pendingURL == nil,
              let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected
        else { return nil }
        return kept.connection.baseUrl
    }

    /// The profile a far start names, as its settings and kept client key
    /// it: trimmed, and the main profile for none.
    private static func farCallProfile(_ profile: String) -> String {
        let profile = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return profile.isEmpty ? "default" : profile
    }

    /// Hangs up whichever live call runs; each stop hands its jobs back.
    private func endEveryLiveCall() {
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
    }

    /// What the minimised call's bar and its sheet's header name while
    /// another dashboard shows: the call's profile and its dashboard's name.
    var callDashboardSubject: String? {
        guard let id = callDashboardOffScreen else { return nil }
        // The name the call's dashboard gives its profile, in
        // profileDisplayName's order but from that dashboard's own store:
        // its main profile's name, a device name until its gateway keeps
        // bot looks (no bot titles stored), a bot's title, Hermes' own name,
        // else the profile's.
        var key = voiceCallProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMain = key.isEmpty || key.lowercased() == "default"
        let mainName = profileAppearanceStore.loadDefaultName(dashboardID: id)
        let titles = profileAppearanceStore.loadBotTitles(dashboardID: id)
        let profile: String
        if isMain, mainName != ProfileAppearanceStore.defaultName {
            profile = mainName
        } else {
            if isMain { key = "default" }
            let deviceName = isMain || !titles.isEmpty ? nil
                : profileAppearanceStore.loadDeviceNames(dashboardID: id)[key]
            profile = deviceName ?? titles[key]
                ?? profileAppearanceStore.loadHermesNames(dashboardID: id)[key]
                ?? (isMain ? mainName : String(key.prefix(1)).uppercased() + String(key.dropFirst()))
        }
        let name = savedDashboardRegistry.dashboard(with: id)?.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return [profile, name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
