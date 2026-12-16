//
//  AppState+PresentedScreens.swift
//  Conduit
//
//  When Conduit exchanges confirmations with the host (on connect, coming
//  to the foreground, a push, after an answer), how an answer by tap is
//  recorded, and the live call's voice tool for them.
//  (PresentedScreens.swift, designs/v2-phase4-presented-screens.md)
//

import Combine
import CoreLocation
import Foundation
import UIKit

extension AppState {
    /// Exchanges when the host's plugin serves it; silent otherwise. With
    /// the profile voice runs on, whose cards a call shows, and with
    /// `everyProfile` (connecting, coming to the front, a confirmation's
    /// push) every profile the dashboard lists after it: a confirmation
    /// another bot asked for shows whichever bot is on screen, as its push
    /// names no profile the phone can read before the exchange (issue 4547).
    /// `deadline`: no profile's exchange starts after it (a background
    /// push's wake has about 30 seconds to report back, and stops waiting
    /// for one still running before then).
    func syncPresentedScreens(everyProfile: Bool = false, deadline: Date? = nil) async {
        let voice = voiceCallProfile
        var profiles = [voice]
        if everyProfile {
            profiles += needsYouProfiles.filter { !Self.profilesMatch($0, voice) }
        }
        await syncPresentedScreens(profiles: profiles, forgettingUnlisted: everyProfile, deadline: deadline)
    }

    /// Exchanges with one profile: the one a confirmation was answered for.
    func syncPresentedScreens(profile: String) async {
        let profile = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        await syncPresentedScreens(profiles: [profile.isEmpty ? voiceCallProfile : profile], forgettingUnlisted: false)
    }

    /// Where the confirmations on screen come from: this dashboard, by id
    /// (or URL), as its answers are kept.
    var presentedScreensDashboard: String? {
        guard let baseUrl = connection?.baseUrl else { return nil }
        return activeDashboardID?.uuidString ?? baseUrl
    }

    private func syncPresentedScreens(profiles: [String], forgettingUnlisted: Bool, deadline: Date? = nil) async {
        guard notifierPlugin.reports(PresentedScreensSync.capability),
              let dashboard = presentedScreensDashboard,
              let bridge = dashboardTicketBridge else { return }
        // A profile the dashboard no longer lists keeps nothing on screen;
        // a list not read yet removes nothing.
        if forgettingUnlisted, !self.profiles.isEmpty {
            presentedScreens.forget(profilesOtherThan: self.profiles)
        }
        // The first profile (the voice profile's) goes alone, so its
        // confirmations come first on screen as they did; each other
        // profile's exchange is its own scope, so the rest run side by side,
        // a few at a time: N profiles cost about two round trips, not N, and
        // a push's wake reaches them all before its deadline (issue 4579).
        let started = { deadline.map { Date() < $0 } ?? true }
        if let first = profiles.first, started() {
            await exchangePresentedScreens(profile: first, dashboard: dashboard, bridge: bridge)
        }
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            for profile in profiles.dropFirst() {
                if running >= Self.presentedScreensAtOnce {
                    await group.next()
                    running -= 1
                }
                // Another dashboard since: the rest aren't its profiles.
                guard started(), bridge === dashboardTicketBridge else { break }
                group.addTask { @MainActor [weak self] in
                    await self?.exchangePresentedScreens(profile: profile, dashboard: dashboard, bridge: bridge)
                }
                running += 1
            }
        }
        guard bridge === dashboardTicketBridge else { return }
        await openExpectedPresentedMaps()
    }

    /// How many profiles' exchanges run at once.
    static let presentedScreensAtOnce = 4

    private func exchangePresentedScreens(profile: String, dashboard: String, bridge: DashboardTicketBridge) async {
        // Queued before a dashboard switch: it would clear the new one's cards.
        guard bridge === dashboardTicketBridge else { return }
        await presentedScreens.sync(
            dashboard: dashboard, profile: profile, installationID: agentSettings.installationID,
            // Asked as the answer lands: a call started on another
            // profile meanwhile never gets this one's cards.
            takesCards: { [weak self] in
                guard let self else { return false }
                // A call on another dashboard takes none of this one's.
                return self.callDashboardOffScreen == nil && Self.profilesMatch(profile, self.voiceCallProfile)
            },
            // The same dashboard, still listing the profile: an answer
            // landing after the profile went brings nothing back.
            isCurrent: { [weak self] in
                guard let self, bridge === self.dashboardTicketBridge else { return false }
                return self.profiles.isEmpty || self.profiles.contains { Self.profilesMatch($0, profile) }
            }
        ) { [weak self] path, body in
            guard let self, bridge === self.dashboardTicketBridge else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await bridge.requestJSON(path: path, method: "POST", body: body)
        }
    }

    /// Whether a voice conversation is up that can show Hermes' cards.
    var voiceConversationShowsCards: Bool {
        isQwenLiveActive || isGeminiLiveActive || isGrokLiveActive || isLocalLiveActive || showVoiceSheet
    }

    /// Hermes showing a card (`conduit_show`) or ending a reply during a
    /// voice conversation: fetch what it showed. The tool's start comes
    /// before the card is kept, and its end isn't sent when tool progress
    /// is off, so the reply's end fetches too.
    func notePresentedCardEvent(_ event: StreamEvent) {
        guard voiceConversationShowsCards else { return }
        switch event {
        case .toolStart(_, let name, _, _):
            guard name == PresentedCard.toolName else { return }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.voiceConversationShowsCards else { return }
                await self.syncPresentedScreens()
            }
        case .toolComplete(_, let name, _, _):
            guard name == PresentedCard.toolName else { return }
            Task { [weak self] in await self?.syncPresentedScreens() }
        case .messageComplete:
            Task { [weak self] in await self?.syncPresentedScreens() }
        default:
            return
        }
    }

    /// New cards from Hermes: on the call's screen (waiting there while
    /// it's minimised: Hermes has said they're on it), or over a Classic
    /// voice conversation, where one sheet holds them all, cards arriving
    /// while it's open included. Outside a voice conversation they're only
    /// noted.
    func showPresentedCards(_ cards: [PresentedCard]) {
        var unshown: [PresentedCard] = []
        for card in cards {
            let shown = voiceBackgroundJobSupervisor.showOnScreen(
                title: card.title, markdown: card.markdown, cards: card.cards, evenIfHidden: true)
            if shown == nil { unshown.append(card) }
        }
        guard showVoiceSheet, !unshown.isEmpty else { return }
        // A live card replaces the sheet's earlier one of the same name,
        // one that came in the same exchange included.
        var parts = classicVoiceCard == nil ? [] : classicVoiceCardParts
        for card in unshown {
            let live = Set(card.cards.compactMap { $0["live"] as? String })
            if !live.isEmpty {
                parts = parts.compactMap { part -> PresentedCard? in
                    let kept = part.cards.filter { ($0["live"] as? String).map { !live.contains($0) } ?? true }
                    if kept.count == part.cards.count { return part }
                    return kept.isEmpty && part.markdown.isEmpty
                        ? nil : PresentedCard(id: part.id, title: part.title, markdown: part.markdown, cards: kept)
                }
            }
            parts.append(card)
        }
        classicVoiceCardParts = parts
        let title = parts.count == 1 ? parts[0].title : AppLocalization.string("From Hermes")
        // Each card under its own heading when there are several, clipped as
        // the call screen clips its cards.
        let markdown = parts.count == 1 ? parts[0].markdown : parts.map { card in
            card.title.isEmpty ? card.markdown : "### \(card.title)\n\n\(card.markdown)"
        }.joined(separator: "\n\n")
        classicVoiceCard = PresentedCard(
            id: parts.map(\.id).joined(separator: "+"),
            title: String(title.prefix(VoiceBackgroundJobSupervisor.maximumScreenTitleCharacters)),
            markdown: VoiceBackgroundJobSupervisor.clippedScreenMarkdown(markdown),
            cards: parts.flatMap(\.cards)
        )
    }

    /// The profile the chat on screen runs on, which its conduit_present
    /// and conduit_maps store their confirmations under: a Bot Chat's bot
    /// (by every authority, the roster and the chat's durable reference
    /// included), else the workspace's.
    var presentedConfirmChatProfile: String {
        activeBotChatProfile ?? activeProfile
    }

    /// Hermes was seen asking to open Apple Maps (`conduit_maps` navigate)
    /// in the chat on screen: that Go confirmation opens Maps without a tap.
    func noteMapsNavigateExpected(_ promptID: String) {
        // Stored before the tool returned: fetch it now, from the chat's
        // profile (a Bot Chat's bot, not the workspace's).
        let profile = presentedConfirmChatProfile
        mapsNavigateExpected = (promptID, profile, Date().addingTimeInterval(120))
        Task { [weak self] in await self?.syncPresentedScreens(profile: profile) }
    }

    /// The Go confirmation a `conduit_maps` result sent, read from the
    /// tool's JSON answer: only a navigate that was sent.
    nonisolated static func mapsNavigatePromptID(_ output: String?) -> String? {
        guard let data = output?.data(using: .utf8),
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              answer["action"] as? String == "navigate", answer["status"] as? String == "sent",
              let promptID = answer["prompt_id"] as? String, !promptID.isEmpty else { return nil }
        return promptID
    }

    /// The Go confirmation Hermes was just seen sending in the chat on
    /// screen opens Apple Maps at once, with Conduit in front; any other
    /// waits for a tap or a spoken go.
    private func openExpectedPresentedMaps() async {
        guard UIApplication.shared.applicationState == .active,
              let expected = mapsNavigateExpected, expected.until > Date(),
              let prompt = Self.expectedMapsPrompt(in: presentedScreens.prompts, id: expected.promptID,
                                                   profile: expected.profile),
              // Only from the chat the user is looking at.
              let session = prompt.sessionID, session == activeSessionId else { return }
        mapsNavigateExpected = nil
        presentedScreens.answer(prompt, outcome: .confirmed, via: .auto)
        // Reported first, on its own round: Hermes hears the answer before
        // Maps opens. The expectation is spent, so that round opens nothing.
        Task { [weak self] in await self?.syncPresentedScreens(profile: prompt.profile) }
        await openPresentedMaps(prompt)
    }

    /// The Go confirmation expected from a chat: its own bot's, as another
    /// bot's may share the id.
    nonisolated static func expectedMapsPrompt(in prompts: [PresentedConfirm], id: String,
                                               profile: String, at now: Date = Date()) -> PresentedConfirm? {
        prompts.first {
            $0.id == id && profilesMatch($0.profile, profile) && $0.maps != nil && !$0.isExpired(at: now)
        }
    }

    /// Opens Apple Maps for a confirmed Go confirmation.
    func openPresentedMaps(_ prompt: PresentedConfirm) async {
        guard let target = prompt.maps else { return }
        let location = LocationSharingController.shared
        // On this phone only (nothing goes back to Hermes): the user's own
        // saved places, and where they are to find "the nearest Boots" while
        // they share their location with Conduit and haven't paused it.
        let places = location.places
        guard let place = MapsVoiceTool.ref(target.to, places: places), place != .me else {
            errorMessage = AppLocalization.string("Couldn't find that place in Apple Maps.", table: .chat)
            return
        }
        var hint: CLLocation?
        if location.settings.talking || location.settings.background, !location.isPaused() {
            hint = await location.fixes.currentFix(accuracy: LocationFixProvider.desiredAccuracy(for: .area),
                                                   maxAge: 300, timeout: .seconds(2))
        }
        let outcome = await MapsNavigator.open(place, mode: target.mode, places: places, near: hint?.coordinate)
        if case .failed = outcome {
            errorMessage = AppLocalization.string("Couldn't find that place in Apple Maps.", table: .chat)
        }
    }

    /// The bot that asked for a confirmation, named on its panel when it
    /// isn't the one on screen (issue 4547).
    func presentedConfirmOtherBot(_ prompt: PresentedConfirm) -> String? {
        guard !prompt.profile.isEmpty, !Self.profilesMatch(prompt.profile, activeProfile) else { return nil }
        return profileDisplayName(prompt.profile)
    }

    /// Whether a call can answer the confirmation out loud: only one its own
    /// bot asked for, as its model is told only about those.
    func presentedConfirmAnswersAloud(_ prompt: PresentedConfirm) -> Bool {
        callDashboardOffScreen == nil && (prompt.profile.isEmpty || Self.profilesMatch(prompt.profile, voiceCallProfile))
    }

    /// The confirmations a call may hear about and answer: its own bot's,
    /// and none while it runs on another dashboard than the one on screen,
    /// whose confirmations these are.
    var presentedConfirmsForCall: [PresentedConfirm] {
        callDashboardOffScreen == nil ? presentedScreens.prompts(from: voiceCallProfile) : []
    }

    /// The user's answer; reported to the host right away.
    func answerPresentedConfirm(_ prompt: PresentedConfirm, outcome: PresentedConfirmOutcome,
                                via source: PresentedConfirmAnswerSource, editText: String? = nil) async {
        presentedScreens.answer(prompt, outcome: outcome, via: source, editText: editText)
        await reportPresentedAnswer(prompt, outcome: outcome)
    }

    /// An answer already taken: the host hears it, and a confirmed one
    /// opens its Maps directions.
    func reportPresentedAnswer(_ prompt: PresentedConfirm, outcome: PresentedConfirmOutcome) async {
        await syncPresentedScreens(profile: prompt.profile)
        if outcome == .confirmed { await openPresentedMaps(prompt) }
    }

    /// Edit: Hermes hears the user wants changes, and the chat it came from
    /// opens with the preview in the composer to rework and send.
    func editPresentedConfirm(_ prompt: PresentedConfirm) async {
        presentedScreens.answer(prompt, outcome: .edit, via: .tap)
        Task { await syncPresentedScreens(profile: prompt.profile) }
        // Another bot's confirmation: its chat and composer are in its own
        // profile, with or without a chat to open.
        if !prompt.profile.isEmpty, !Self.profilesMatch(prompt.profile, activeProfile) {
            // Another dashboard picked meanwhile keeps its own draft.
            let dashboard = presentedScreensDashboard
            await switchProfile(to: prompt.profile)
            guard Self.profilesMatch(prompt.profile, activeProfile), presentedScreensDashboard == dashboard else {
                if errorMessage == nil {
                    errorMessage = AppLocalization.string("Couldn't open the chat to edit it. Hermes knows you want changes.", table: .chat)
                }
                return
            }
        }
        if let session = prompt.sessionID {
            dismissSidebarDrawer(opening: session != activeSessionId)
            guard await openSession(session) else {
                // Hermes already knows; say why the draft didn't appear.
                if errorMessage == nil {
                    errorMessage = AppLocalization.string("Couldn't open the chat to edit it. Hermes knows you want changes.", table: .chat)
                }
                return
            }
        }
        prefillComposer(Self.plainText(fromMarkdown: prompt.preview))
    }

    private static func plainText(fromMarkdown markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let attributed = try? AttributedString(markdown: MarkdownTildes.escapingLone(markdown), options: options) else { return markdown }
        return String(attributed.characters)
    }

    /// The user's last turn in the running live call.
    func liveCallLastUserTurn() -> (id: UUID?, text: String) {
        let transcript: [VoiceConversationTranscriptEntry]
        if isQwenLiveActive {
            transcript = qwenLiveController.transcript
        } else if isGeminiLiveActive {
            transcript = geminiLiveController.transcript
        } else if isGrokLiveActive {
            transcript = grokLiveController.transcript
        } else if isGPTLiveActive {
            transcript = gptLiveController.transcript
        } else if isLocalLiveActive {
            transcript = localLiveController.transcript
        } else if let turn = watchCallUserTurn {
            return (turn.id, turn.text)
        } else {
            return (nil, "")
        }
        let turn = transcript.last(where: { $0.speaker == .user })
        return (turn?.id, turn?.text ?? "")
    }

    /// The live call's confirmation tool, when the host serves them.
    var presentVoiceTools: [VoiceHostTool] {
        notifierPlugin.reports(PresentedScreensSync.capability) ? [PresentVoiceTool.tool] : []
    }

    func callPresentVoiceTool(_ arguments: [String: Any]) async -> [String: String] {
        // A call on another dashboard: these confirmations aren't its host's.
        if callDashboardOffScreen != nil {
            return (arguments["action"] as? String ?? "list") == "list"
                ? ["confirmations": "[]"] : ["error": PresentVoiceTool.noSuchConfirmation]
        }
        return await PresentVoiceTool.run(
            arguments, sync: presentedScreens, profile: voiceCallProfile,
            lastUserTurn: { [weak self] in self?.liveCallLastUserTurn() ?? (nil, "") }
        ) { prompt, outcome in
            presentedScreens.answer(prompt, outcome: outcome, via: .voice)
            // Reported in the background: the call hears the outcome now.
            Task { [weak self] in
                await self?.syncPresentedScreens(profile: prompt.profile)
                if outcome == .confirmed { await self?.openPresentedMaps(prompt) }
            }
        }
    }

    /// The confirmation a GPT-Live call's spoken yes or no answers: the one
    /// thing waiting on the user, the call's own bot's, and the panel on
    /// screen (a Link's question only declines, as with the call's tool).
    /// Nil when nothing or more than one thing waits, as Classic reads it,
    /// since which one a bare yes meant would be a guess, or when another
    /// bot's panel shows in front of it (issue 4605).
    func presentedConfirmForCallSpeech() -> PresentedConfirm? {
        let waiting = spokenApprovalsWaiting()
        guard waiting.count == 1, let prompt = waiting.presented.first, !prompt.isExpired(),
              presentedScreens.current?.isSame(as: prompt) == true else { return nil }
        return prompt
    }

    /// GPT-Live's spoken answer, taken as a tap would be. True when taken;
    /// false when it was answered (or went) meanwhile, and the tap stands;
    /// nil when these words can't answer it: it's no longer the one on
    /// screen, or the user's turn was already under way when it appeared
    /// (the turn noted as it showed), so the words go on as usual.
    /// `turnEntries` are the transcript entries the finished turn was
    /// spoken in: a turn split by the model's words has several, and the
    /// panel noted against any of them showed while it was under way. With
    /// none (a turn that came whole), the call's latest user turn.
    func answerPresentedConfirmBySpeech(_ prompt: PresentedConfirm, outcome: PresentedConfirmOutcome,
                                        turnEntries: [UUID]) -> Bool? {
        guard presentedConfirmsForCall.contains(where: { $0.isSame(as: prompt) && !$0.isExpired() }) else { return false }
        guard presentedConfirmForCallSpeech()?.isSame(as: prompt) == true else { return nil }
        if let shownAfter = presentedScreens.userTurnWhenShown[prompt.panelKey] {
            let turn = turnEntries.isEmpty ? [liveCallLastUserTurn().id].compactMap { $0 } : turnEntries
            if turn.contains(shownAfter) { return nil }
        }
        presentedScreens.answer(prompt, outcome: outcome, via: .voice)
        // Reported (and Maps opened) in the background: the call hears now.
        Task { [weak self] in await self?.reportPresentedAnswer(prompt, outcome: outcome) }
        return true
    }

    /// Tells the running call about each confirmation that arrives while it
    /// runs, so the user can answer it out loud.
    func watchPresentedConfirms(for mode: LiveVoiceModeName) -> AnyCancellable {
        // By profile and id: two bots' confirmations may share an id.
        var known = Set(presentedScreens.prompts.map(\.panelKey))
        // Another bot's confirmation waits on its panel for a tap: the
        // call's model never hears what it says.
        let turnAtStart = liveCallLastUserTurn().id
        for prompt in presentedScreens.prompts { presentedScreens.noteShown(prompt, userTurn: turnAtStart) }
        // Those already waiting are told as the call's session begins, as one
        // that shows during it is: otherwise its model never hears of them, and
        // a yes to its own question would answer one unseen (issue 4682).
        // GPT-Live, which answers from the user's words, has them in its
        // briefing instead, so they're told before its opening and before a
        // yes, not at its first pause (livePresentedConfirmsInstructions). A
        // reconnect prepares the call's tools again, so its session hears them too.
        if mode != .gptLive { announcePresentedConfirms(presentedScreens.prompts, mode: mode) }
        return presentedScreens.$prompts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] prompts in
                guard let self else { return }
                let fresh = prompts.filter { !known.contains($0.panelKey) }
                known = Set(prompts.map(\.panelKey))
                let turn = self.liveCallLastUserTurn().id
                for prompt in fresh { self.presentedScreens.noteShown(prompt, userTurn: turn) }
                guard self.isQwenLiveActive || self.isGeminiLiveActive || self.isGPTLiveActive
                    || self.isGrokLiveActive || self.isLocalLiveActive else { return }
                self.announcePresentedConfirms(fresh, mode: mode)
            }
    }

    /// The call's own bot's confirmations waiting as its session begins, for
    /// GPT-Live's briefing: its model hears of them before its opening, so
    /// a yes isn't taken for a panel it never named (issue 4682). Empty when
    /// this call doesn't take confirmations.
    func livePresentedConfirmsInstructions(mode: LiveVoiceModeName) -> String {
        let supervisor = voiceBackgroundJobSupervisor
        guard supervisor.hostToolsMode == mode, supervisor.hostTools.contains(where: { $0.key == PresentVoiceTool.key })
        else { return "" }
        let waiting = presentedConfirmsForCall.filter { !$0.isExpired() }
        return waiting.isEmpty ? "" : "\n\n" + waiting.map { PresentVoiceTool.note(for: $0, mode: mode) }.joined(separator: "\n")
    }

    /// Tells the call's model about the call's own bot's confirmations among
    /// these, so the user can answer them out loud. Another bot's waits on
    /// its panel for a tap.
    private func announcePresentedConfirms(_ prompts: [PresentedConfirm], mode: LiveVoiceModeName) {
        let supervisor = voiceBackgroundJobSupervisor
        guard callDashboardOffScreen == nil, supervisor.hostToolsMode == mode else { return }
        let callProfile = voiceCallProfile
        for prompt in prompts where Self.profilesMatch(prompt.profile, callProfile) && !prompt.isExpired() {
            supervisor.notePhoneChange(PresentVoiceTool.note(for: prompt, mode: mode))
        }
    }
}
