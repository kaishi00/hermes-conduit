//
//  AppState+ScreenQuestion.swift
//  Conduit
//
//  Ask Hermes About Screen: the screenshot handed over by the Shortcuts
//  action waits on a chat as its *pending screenshot*, and the next new
//  turn sent there carries it (`submitComposer` takes it), whether the
//  question is typed or spoken. Design:
//  /mnt/project-files/designs/ask-hermes-about-screen.md
//

import Foundation

/// Where a picture waiting on a chat came from, for what a call hears
/// and what the voice banner says.
enum SharedPictureKind: Equatable {
    /// Ask Hermes About Screen's screenshot.
    case screenshot
    /// A photo taken with a voice screen's Camera.
    case photo
}

/// One screenshot waiting on a chat for the next question sent there. A
/// photo taken during a voice conversation waits the same way.
struct PendingScreenshot: Equatable {
    let sessionID: String
    let attachment: Attachment
    /// The dashboard the chat belongs to; a screenshot never joins
    /// another dashboard's chat, however their session ids line up.
    let dashboardID: UUID?
    var kind: SharedPictureKind = .screenshot
}

/// Asks the composer of one chat to take focus. Another chat's composer
/// drops it.
struct ComposerFocusRequest: Equatable {
    let id = UUID()
    let sessionID: String
}

/// A screenshot Hermes couldn't take yet, with the profile its shortcut
/// named.
struct ParkedScreenQuestion: Equatable {
    let request: ScreenQuestionRequest
    let profile: String?
    /// The dashboard the screenshot was taken for: it resumes only there.
    let dashboardID: UUID?
}

/// Pure rules for where a screenshot goes.
enum ScreenQuestionPolicy {
    /// Eric's "Recent chat" rule: a screenshot joins the chat on screen
    /// when Conduit was in use this recently, so switching between Conduit
    /// and the app with the problem keeps one conversation. Otherwise it
    /// starts a new chat and never lands in one from hours ago.
    static let recentChatWindow: TimeInterval = 5 * 60

    /// Screenshots kept in memory at once; the oldest is dropped.
    static let maximumPendingScreenshots = 4

    static func continuesOpenChat(lastLeftForegroundAt: Date?, enqueuedAt: Date, hasOpenChat: Bool) -> Bool {
        guard hasOpenChat, let lastLeftForegroundAt else { return false }
        return enqueuedAt.timeIntervalSince(lastLeftForegroundAt) <= recentChatWindow
    }

    /// How long Conduit must already be on screen before the screenshot
    /// for it to count as taken in Conduit, not by the launch that
    /// brought Conduit up.
    static let onScreenGrace: TimeInterval = 5

    /// A press inside Conduit may never take the scene off screen, so no
    /// departure is stamped: being on screen when the screenshot was
    /// taken counts as using Conduit now.
    static func wasOnScreen(activeSince: Date?, enqueuedAt: Date) -> Bool {
        guard let activeSince else { return false }
        return enqueuedAt.timeIntervalSince(activeSince) >= onScreenGrace
    }
}

/// Which voice takes a screen question. It starts in the profile's own
/// voice mode, and reliable Live delegation is a device-test gate (Eric,
/// 2026-10-05): an engine that doesn't reliably hand the first screenshot
/// question to Hermes comes off this list, and its profiles take screen
/// questions in classic voice.
enum ScreenQuestionVoiceRouting {
    static let liveEngines: Set<VoiceCallEngine> = [.gptLive, .geminiLive, .grokLive]

    /// The live engine for a screen question: the profile's own when it is
    /// cleared, otherwise nil (classic voice).
    static func liveEngine(
        for configured: VoiceCallEngine?,
        allowed: Set<VoiceCallEngine> = liveEngines
    ) -> VoiceCallEngine? {
        guard let configured, allowed.contains(configured) else { return nil }
        return configured
    }
}

extension AppState {
    // MARK: - Pending screenshot

    func pendingScreenshot(forSession sessionID: String?) -> Attachment? {
        pendingScreenshotIndex(forSession: sessionID).map { pendingScreenshots[$0].attachment }
    }

    /// A newer screenshot (or photo) for the same chat replaces the older one.
    func setPendingScreenshot(_ attachment: Attachment, forSession sessionID: String, kind: SharedPictureKind = .screenshot) {
        if let index = pendingScreenshotIndex(forSession: sessionID) {
            let onCallsChat = isOnLiveCallsChat(pendingScreenshots[index].attachment)
            let replaced = pendingScreenshots.remove(at: index)
            if replaced.attachment.uri != attachment.uri {
                Self.deleteStagedScreenshot(replaced.attachment)
                voiceBackgroundJobSupervisor.replaceScreenshotNote(
                    replaced.attachment.uri, with: attachment.uri, inInstructions: onCallsChat
                )
            }
        }
        pendingScreenshots.append(
            PendingScreenshot(sessionID: sessionID, attachment: attachment, dashboardID: activeDashboardID, kind: kind)
        )
        trimPendingScreenshots()
    }

    /// The composer's remove button: the screenshot never leaves the phone.
    func discardPendingScreenshot(forSession sessionID: String?) {
        guard let index = pendingScreenshotIndex(forSession: sessionID) else { return }
        let removed = pendingScreenshots[index].attachment
        let kind = pendingScreenshots[index].kind
        let onCallsChat = isOnLiveCallsChat(removed)
        pendingScreenshots.remove(at: index)
        Self.deleteStagedScreenshot(removed)
        // A live call told about it hears that it's gone.
        voiceBackgroundJobSupervisor.retractScreenshotNote(attachmentURI: removed.uri, inInstructions: onCallsChat, kind: kind)
    }

    /// Waiting on a live call's chat, a screenshot was named in the call's
    /// instructions if the call started with it.
    private func isOnLiveCallsChat(_ screenshot: Attachment) -> Bool {
        voiceBackgroundJobSupervisor.liveThread.map { pendingScreenshot(forThread: $0) == screenshot } ?? false
    }

    /// Hands the chat's screenshot to the send that carries it. The staged
    /// file stays: the sent bubble previews from it.
    func takePendingScreenshot(forSession sessionID: String?) -> Attachment? {
        takePendingScreenshotEntry(forSession: sessionID)?.attachment
    }

    /// The same, with the id it was kept under, so a failed send puts it
    /// back under that id.
    func takePendingScreenshotEntry(forSession sessionID: String?) -> PendingScreenshot? {
        guard let index = pendingScreenshotIndex(forSession: sessionID) else { return nil }
        return pendingScreenshots.remove(at: index)
    }

    /// A send that failed puts its screenshot back, unless a newer one
    /// already landed on the chat meanwhile. It goes back under the
    /// dashboard it was taken from, even when another is active by now.
    func restorePendingScreenshot(_ entry: PendingScreenshot) {
        if let index = pendingScreenshotIndex(forSession: entry.sessionID, dashboardID: entry.dashboardID) {
            // It will never be sent now.
            if pendingScreenshots[index].attachment.uri != entry.attachment.uri {
                Self.deleteStagedScreenshot(entry.attachment)
            }
            return
        }
        pendingScreenshots.append(entry)
        trimPendingScreenshots()
    }

    private func trimPendingScreenshots() {
        while pendingScreenshots.count > ScreenQuestionPolicy.maximumPendingScreenshots {
            let dropped = pendingScreenshots[0].attachment
            let kind = pendingScreenshots[0].kind
            let onCallsChat = isOnLiveCallsChat(dropped)
            pendingScreenshots.removeFirst()
            Self.deleteStagedScreenshot(dropped)
            // A live call told about it hears that it's gone, as if removed.
            voiceBackgroundJobSupervisor.retractScreenshotNote(attachmentURI: dropped.uri, inInstructions: onCallsChat, kind: kind)
        }
    }

    /// Only the dashboard the screenshot was staged for can take it: the
    /// active one unless a caller names the dashboard it belongs to.
    private func pendingScreenshotIndex(forSession sessionID: String?) -> Int? {
        pendingScreenshotIndex(forSession: sessionID, dashboardID: activeDashboardID)
    }

    private func pendingScreenshotIndex(forSession sessionID: String?, dashboardID: UUID?) -> Int? {
        guard let sessionID, !sessionID.isEmpty, !pendingScreenshots.isEmpty else { return nil }
        if let exact = pendingScreenshots.lastIndex(where: {
            $0.sessionID == sessionID && $0.dashboardID == dashboardID
        }) {
            return exact
        }
        // Reopened, the chat runs under a new runtime id; its own ids
        // still name it.
        let ids = screenshotChatIDs(for: sessionID)
        return pendingScreenshots.lastIndex {
            $0.dashboardID == dashboardID && !ids.isDisjoint(with: screenshotChatIDs(for: $0.sessionID))
        }
    }

    static func deleteStagedScreenshot(_ attachment: Attachment) {
        guard let url = URL(string: attachment.uri), url.isFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The screenshot waiting on a live call's chat.
    func pendingScreenshot(forThread thread: VoiceThreadTarget) -> Attachment? {
        pendingScreenshotEntry(forThread: thread)?.attachment
    }

    /// The same, with where it came from.
    func pendingScreenshotEntry(forThread thread: VoiceThreadTarget) -> PendingScreenshot? {
        for id in [thread.runtimeSessionID, thread.storedSessionID].compactMap({ $0 }) {
            if let index = pendingScreenshotIndex(forSession: id) { return pendingScreenshots[index] }
        }
        return nil
    }

    /// The screenshot the voice on screen will ask about: a live call's
    /// chat's, or the classic conversation's.
    var voiceScreenshot: Attachment? {
        if isLiveVoiceCallActive {
            return voiceBackgroundJobSupervisor.liveThread.flatMap { pendingScreenshot(forThread: $0) }
        }
        return pendingScreenshot(forSession: activeSessionId)
    }

    /// Whether the picture the voice will ask about is a screenshot or a
    /// photo, for the banner over the call.
    var voiceScreenshotKind: SharedPictureKind {
        let entry: PendingScreenshot?
        if isLiveVoiceCallActive {
            entry = voiceBackgroundJobSupervisor.liveThread.flatMap { pendingScreenshotEntry(forThread: $0) }
        } else {
            entry = pendingScreenshotIndex(forSession: activeSessionId).map { pendingScreenshots[$0] }
        }
        return entry?.kind ?? .screenshot
    }

    /// The voice sheet's remove button.
    func discardVoiceScreenshot() {
        guard isLiveVoiceCallActive else {
            discardPendingScreenshot(forSession: activeSessionId)
            return
        }
        guard let thread = voiceBackgroundJobSupervisor.liveThread else { return }
        for id in [thread.runtimeSessionID, thread.storedSessionID].compactMap({ $0 }) {
            discardPendingScreenshot(forSession: id)
        }
    }

    // MARK: - Moving to a new chat

    /// What a new chat for the screenshot needs: Hermes ready, and the chat
    /// on screen already in use. An empty chat is already new.
    private var canStartChatForScreenshot: Bool {
        isReadyForScreenshotChat
            && activeRoomSurface == nil && offlineChatPresentation == nil
            && (!messages.isEmpty || turnState.isRunning)
    }

    /// Hermes can start a chat now: connected, and no switch under way.
    private var isReadyForScreenshotChat: Bool {
        isConnected && !isConnecting && !isProfileSwitching
    }

    private static var screenshotChatNotStartedMessage: String {
        AppLocalization.string("Hermes could not start a new chat, so the screenshot is still in this one.", table: .phone)
    }

    /// "New Chat" beside the screenshot in the composer. A screenshot the
    /// running voice is asking about moves from the voice sheet instead.
    var canMoveComposerScreenshotToNewChat: Bool {
        guard canStartChatForScreenshot,
              let screenshot = pendingScreenshot(forSession: activeSessionId) else { return false }
        return !(isVoiceInUse && voiceScreenshot == screenshot)
    }

    /// "New Chat" on the voice sheet's screenshot banner. A call whose chat
    /// isn't on screen doesn't get it: if no new chat could start, voice
    /// couldn't start again on that chat.
    var canMoveVoiceScreenshotToNewChat: Bool {
        guard canStartChatForScreenshot, voiceScreenshot != nil else { return false }
        if isLiveVoiceCallActive, let thread = voiceBackgroundJobSupervisor.liveThread {
            return isOpenChat(thread)
        }
        return true
    }

    /// The composer's New Chat: moves the chat's screenshot, with what was
    /// typed beside it, to a fresh chat and readies the keyboard there.
    /// Voice running on another chat is left alone. When no chat can
    /// start, both stay where they were.
    @discardableResult
    func moveComposerScreenshotToNewChat(carrying text: String = "") async -> Bool {
        guard isReadyForScreenshotChat else {
            restoreComposerText(text)
            errorMessage = Self.screenshotChatNotStartedMessage
            return false
        }
        // Gone already (sent or removed): nothing is left to move.
        guard let entry = takePendingScreenshotEntry(forSession: activeSessionId) else {
            restoreComposerText(text)
            return false
        }
        let created = await startChatForScreenshot(entry)
        restoreComposerText(text)
        guard let created else { return false }
        requestComposerFocus(on: created)
        return true
    }

    /// The voice sheet's New Chat: ends the voice, moves its screenshot to
    /// a fresh chat and starts voice again there. When no chat can start,
    /// voice starts again on the screenshot where it was. Either way it
    /// starts as a new screenshot's does: the keyboard when a reply is
    /// still running or voice isn't set up.
    @discardableResult
    func moveVoiceScreenshotToNewChat() async -> Bool {
        guard isReadyForScreenshotChat else {
            // Voice keeps going, with the screenshot.
            errorMessage = Self.screenshotChatNotStartedMessage
            return false
        }
        guard let entry = takeVoiceScreenshotEntry() else { return false }
        // Ended first: a new chat replaces the one the voice is talking in.
        if showVoiceSheet || voiceConversationController.hasLiveVoiceSession { closeVoiceConversation() }
        endLiveVoiceCall()
        let created = await startChatForScreenshot(entry)
        await startScreenQuestionInput(.voice, on: created ?? entry.sessionID)
        return created != nil
    }

    /// Starts a chat and moves the screenshot onto it. When none starts,
    /// the screenshot goes back where it was and the user is told.
    private func startChatForScreenshot(_ entry: PendingScreenshot) async -> String? {
        let earlierError = errorMessage
        // Only the chat this creation opened, while it is still open: one
        // another creation opened meanwhile doesn't take the screenshot.
        guard let created = await createNewSession(), activeSessionId == created else {
            restorePendingScreenshot(entry)
            // Where the screenshot is first, then Hermes's own reason when
            // this attempt gave one.
            let reason = errorMessage != earlierError ? errorMessage : nil
            errorMessage = [Self.screenshotChatNotStartedMessage, reason]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return nil
        }
        setPendingScreenshot(entry.attachment, forSession: created, kind: entry.kind)
        return created
    }

    /// The screenshot the voice sheet shows, taken off its chat without
    /// deleting the file.
    private func takeVoiceScreenshotEntry() -> PendingScreenshot? {
        guard isLiveVoiceCallActive, let thread = voiceBackgroundJobSupervisor.liveThread else {
            return takePendingScreenshotEntry(forSession: activeSessionId)
        }
        for id in [thread.runtimeSessionID, thread.storedSessionID].compactMap({ $0 }) {
            if let entry = takePendingScreenshotEntry(forSession: id) { return entry }
        }
        return nil
    }

    private func restoreComposerText(_ text: String) {
        guard !text.isEmpty else { return }
        prefillComposer(text)
    }

    // MARK: - Opening the chat

    /// The router's handler for an Ask Hermes About Screen launch. Returns
    /// false only while Hermes isn't connected: the router then fails the
    /// request and the screenshot is parked.
    func openScreenQuestion(_ intent: PendingVoiceIntent) async -> Bool {
        guard let request = intent.screenQuestion else { return true }
        noteScreenQuestion(request)
        return await openScreenQuestion(request, profile: intent.profile, resumingParked: false)
    }

    /// A launch that found Hermes gone was superseded meanwhile. The newest
    /// screenshot wins: this one is dropped when a newer one exists, and
    /// kept when something else (a Siri or wake phrase launch) took over.
    func settleSupersededScreenQuestion(
        _ request: ScreenQuestionRequest,
        profile: String?,
        newerScreenQuestionPending: Bool
    ) {
        if newerScreenQuestionPending || isOutdated(request) {
            Self.deleteStagedScreenshot(request.attachment)
        } else {
            parkScreenQuestion(request, profile: profile)
        }
    }

    private func noteScreenQuestion(_ request: ScreenQuestionRequest) {
        if let newest = newestScreenQuestionAt, newest >= request.enqueuedAt { return }
        newestScreenQuestionAt = request.enqueuedAt
    }

    /// A newer screenshot was routed or parked since this one was taken.
    private func isOutdated(_ request: ScreenQuestionRequest) -> Bool {
        newestScreenQuestionAt.map { $0 > request.enqueuedAt } ?? false
    }

    /// Sign-out: screenshots waiting for a question belong to the
    /// signed-out user, like drafts.
    func discardScreenQuestions() {
        for pending in pendingScreenshots {
            Self.deleteStagedScreenshot(pending.attachment)
        }
        pendingScreenshots = []
        if let parked = parkedScreenQuestion {
            Self.deleteStagedScreenshot(parked.request.attachment)
        }
        parkedScreenQuestion = nil
        newestScreenQuestionAt = nil
    }

    /// Keeps a screenshot Hermes couldn't take yet. The newest one wins.
    func parkScreenQuestion(_ request: ScreenQuestionRequest, profile: String?) {
        guard !isOutdated(request) else {
            Self.deleteStagedScreenshot(request.attachment)
            return
        }
        noteScreenQuestion(request)
        if let parked = parkedScreenQuestion, parked.request.attachment.uri != request.attachment.uri {
            Self.deleteStagedScreenshot(parked.request.attachment)
        }
        parkedScreenQuestion = ParkedScreenQuestion(
            request: request, profile: profile, dashboardID: activeDashboardID
        )
        parkedScreenQuestionRevision &+= 1
    }

    /// Attaches a screenshot kept through an outage once Hermes connects and
    /// Conduit settles. Back on screen within the launch window, it starts
    /// as the press asked (voice, or its question sent). Later, the user is
    /// in Conduit by then, so it joins the chat on screen (or a new chat,
    /// when the shortcut named a profile or asked for a new chat), with
    /// the keyboard: never the
    /// microphone, and a question waits in the composer rather than being
    /// sent long after it was asked.
    func resumeParkedScreenQuestion(now: Date = Date()) async {
        guard isConnected, !isConnecting, !isProfileSwitching, !isSettlingConnection,
              let parked = parkedScreenQuestion else { return }
        // A screenshot parked for one dashboard never joins another's
        // chat: it waits for its own dashboard to connect again.
        guard parked.dashboardID == activeDashboardID else { return }
        parkedScreenQuestion = nil
        let isLate = now.timeIntervalSince(parked.request.enqueuedAt) >= PendingVoiceLaunchPolicy.externalLaunchBudget
        // Off screen, voice can't start: it waits with the keyboard.
        let isOffScreen = !isSceneActive
        if !(await openScreenQuestion(parked.request, profile: parked.profile, resumingParked: isLate || isOffScreen)) {
            // The connection dropped again before a chat opened. It still
            // belongs to its own dashboard, even if another opened meanwhile.
            holdScreenQuestion(parked.request, profile: parked.profile, dashboardID: parked.dashboardID)
        }
    }

    /// Starts the waiter that attaches the parked screenshot once Conduit
    /// settles. Only one runs: a wake-up while it's busy (a newer
    /// screenshot parked as it places one, or the connection changing)
    /// gets one more pass when it's done. It is never cancelled, since its
    /// resume can switch profiles and open chats, and stopping that
    /// halfway would lose the screenshot.
    func scheduleParkedScreenQuestionResume(recheck: Duration) {
        guard parkedScreenQuestionResumeTask == nil else {
            parkedScreenQuestionNeedsAnotherPass = true
            return
        }
        parkedScreenQuestionResumeTask = Task { [weak self] in
            repeat {
                self?.parkedScreenQuestionNeedsAnotherPass = false
                await self?.resumeParkedScreenQuestionOnceSettled(recheck: recheck)
            } while self?.parkedScreenQuestionNeedsAnotherPass == true
            self?.parkedScreenQuestionResumeTask = nil
        }
    }

    /// Attaches the parked screenshot once Conduit settles. Part of settling
    /// isn't published, so it's re-checked every `recheck`; the check and
    /// the resume run without a suspension between them, so settling can't
    /// restart in between and strand the screenshot.
    func resumeParkedScreenQuestionOnceSettled(recheck: Duration) async {
        while isConnected, parkedScreenQuestion != nil, isSettlingConnection {
            do { try await Task.sleep(for: recheck) } catch { return }
        }
        await resumeParkedScreenQuestion()
    }

    /// Keeps a screenshot no chat could take yet, without a revision bump:
    /// it is tried again when the connection changes, never in a loop. A
    /// newer screenshot parked meanwhile wins.
    private func holdScreenQuestion(_ request: ScreenQuestionRequest, profile: String?, dashboardID: UUID?) {
        // A newer screenshot placed while this one waited wins.
        guard !isOutdated(request) else {
            Self.deleteStagedScreenshot(request.attachment)
            return
        }
        if let parked = parkedScreenQuestion {
            if parked.request.attachment.uri != request.attachment.uri {
                Self.deleteStagedScreenshot(request.attachment)
            }
            return
        }
        parkedScreenQuestion = ParkedScreenQuestion(
            request: request, profile: profile, dashboardID: dashboardID
        )
    }

    private func openScreenQuestion(
        _ request: ScreenQuestionRequest,
        profile: String?,
        resumingParked: Bool
    ) async -> Bool {
        guard isConnected else { return false }
        guard !isOutdated(request) else {
            Self.deleteStagedScreenshot(request.attachment)
            return true
        }
        // The dashboard the screenshot is for: the awaits below can let
        // another one open.
        let dashboardID = activeDashboardID
        // A newer press replaces a screenshot kept from an outage.
        if !resumingParked, let parked = parkedScreenQuestion {
            parkedScreenQuestion = nil
            if parked.request.attachment.uri != request.attachment.uri {
                Self.deleteStagedScreenshot(parked.request.attachment)
            }
        }
        let requestedProfile = PendingVoiceLaunchPolicy.normalizedProfile(profile)
        var switchedProfile = false
        if let requestedProfile, requestedProfile != activeProfile, isCallEndingProfileSwitch {
            // The switch would end the call running, which a screenshot is
            // often asked during: it stays in this profile and the call goes
            // on (issue 2390, as #1297's refusals). A live call that goes on
            // across the switch (all-live stage 2) lets it switch.
            showCallRefusal(AppLocalization.string("A call is running, so the screenshot is in this profile, not the one the shortcut asked for.", table: .phone))
        } else if let requestedProfile, requestedProfile != activeProfile {
            await switchProfile(to: requestedProfile)
            guard isConnected else { return false }
            if requestedProfile == activeProfile {
                switchedProfile = true
            } else {
                // Kept, not dropped: it waits in the profile on screen.
                errorMessage = AppLocalization.string("Conduit could not open the profile the shortcut asked for, so the screenshot is in this one.", table: .phone)
            }
        }

        // A live call attached to a chat takes the screenshot on that chat,
        // so the call's next question carries it. Only a turn sent from the
        // chat on screen carries an attachment (an off-screen thread turn is
        // text only), so a chat that can't come on screen (a Bot Chat, which
        // opens in the bot's profile, or a failed open) leaves the
        // screenshot in the chat that is, sent with its next message, and
        // the call is told so. A call on another profile than the one on
        // screen (it went on across a switch) leaves it there too: its chat
        // would open by switching back.
        if !switchedProfile, isLiveVoiceCallActive, callProfileOffScreen == nil,
           let thread = voiceBackgroundJobSupervisor.liveThread, thread.profile == nil, !isOpenChat(thread) {
            _ = await openSession(thread.storedSessionID ?? thread.runtimeSessionID)
            guard isConnected else { return false }
        }

        let hasOpenChat = activeSessionId != nil && activeRoomSurface == nil && offlineChatPresentation == nil
        let continuesOpenChat: Bool
        if switchedProfile {
            continuesOpenChat = false
        } else if request.startsNewChat, !isVoiceInUse {
            // The shortcut asked for a new chat. A call already running
            // keeps the screenshot in its chat: that's where the user is.
            continuesOpenChat = false
        } else if resumingParked || isVoiceInUse || ScreenQuestionPolicy.wasOnScreen(
            activeSince: isSceneActive ? sceneActiveSince : nil,
            enqueuedAt: request.enqueuedAt
        ) {
            // The user is in Conduit now, or talking in that chat.
            continuesOpenChat = hasOpenChat
        } else {
            continuesOpenChat = ScreenQuestionPolicy.continuesOpenChat(
                lastLeftForegroundAt: lastLeftForegroundAt,
                enqueuedAt: request.enqueuedAt,
                hasOpenChat: hasOpenChat
            )
        }
        // An empty new chat is as good as a fresh one.
        let openChatIsEmpty = hasOpenChat && messages.isEmpty && turnState == .idle
        // A chat whose restore failed is still the one on screen, a saved
        // copy over it or not: a new chat would pull the person out of it.
        // A shortcut that asked for another chat still gets one.
        let keepsFailedChat = openChatOpenFailed && !switchedProfile
            && (!request.startsNewChat || isVoiceInUse)
        let sessionID: String
        if let open = activeSessionId, continuesOpenChat || openChatIsEmpty || keepsFailedChat {
            sessionID = open
        } else {
            // Only the chat this creation opened, while it is still open.
            guard let created = await createNewSession(), activeSessionId == created else {
                guard isConnected else { return false }
                // Kept, not dropped: tried again once the connection settles.
                // A profile that couldn't open is tried again too.
                holdScreenQuestion(request, profile: requestedProfile, dashboardID: dashboardID)
                errorMessage = AppLocalization.string("Hermes could not start a chat for the screenshot. It's kept and will be attached once Hermes is ready.", table: .phone)
                return true
            }
            sessionID = created
        }

        // A newer screenshot placed while this launch waited wins.
        guard !isOutdated(request) else {
            Self.deleteStagedScreenshot(request.attachment)
            return true
        }
        setPendingScreenshot(request.attachment, forSession: sessionID)
        showSidebar = false
        if let question = request.question, !question.isEmpty {
            if resumingParked || turnState != .idle || Self.parseSlashCommand(question) != nil {
                // Not sent into a running reply as a steer, nor long after
                // it was asked, nor run as a command: it waits in the
                // composer.
                prefillComposer(question)
                // Held until the composer unlocks.
                requestComposerFocus(on: sessionID)
            } else {
                // A reply found running (a stale idle state) gets no steer
                // either. A send that fails leaves the question in the
                // composer, beside the screenshot.
                let sent = await submitComposer(text: question, onBusy: {})
                if !sent {
                    prefillComposer(question)
                    // Held until the composer unlocks.
                    requestComposerFocus(on: sessionID)
                }
            }
        } else if isVoiceInUse {
            // A conversation already running takes it: its next question
            // carries it.
            noteScreenshotToLiveCall(request.attachment, on: sessionID)
        } else if resumingParked {
            requestComposerFocus(on: sessionID)
        } else {
            await startScreenQuestionInput(request.startWith ?? .voice, on: sessionID)
        }
        return true
    }

    /// No question came with the screenshot: start the profile's voice
    /// (closing it leaves the keyboard with the screenshot), or the
    /// keyboard when the shortcut asks for it. A turn still running in the
    /// chat gets the keyboard: the screenshot waits for a new turn.
    private func startScreenQuestionInput(_ start: ScreenQuestionStart, on sessionID: String) async {
        // A call running anywhere (the Watch, CarPlay, a call from Hermes)
        // keeps going: a new voice conversation would replace it, so the
        // screenshot waits for typing instead (issue 2390).
        guard start == .voice, turnState == .idle, !isVoiceCallInProgress else {
            requestComposerFocus(on: sessionID)
            return
        }
        if ScreenQuestionVoiceRouting.liveEngine(for: configuredLiveVoiceEngine(profile: activeProfile)) == nil {
            // Classic voice: a profile without it set up gets the keyboard.
            await refreshVoiceCapabilities()
            guard canStartVoiceConversation else {
                requestComposerFocus(on: sessionID)
                return
            }
        }
        // Again after this capability read: a call answered meanwhile keeps
        // going too. Classic voice reads the capabilities once more before
        // it arms, and stops there for a call the same way (yieldsToACall).
        guard !isVoiceCallInProgress else {
            requestComposerFocus(on: sessionID)
            return
        }
        let intent = PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .screenQuestion)
        if !(await openVoiceConversation(intent)) {
            requestComposerFocus(on: sessionID)
        }
    }

    /// A live call attached to the chat hears, quietly, that a screenshot
    /// arrived: it can't see it, and the chat's next turn carries it.
    private func noteScreenshotToLiveCall(_ screenshot: Attachment, on sessionID: String) {
        guard isLiveVoiceCallActive else { return }
        guard let thread = voiceBackgroundJobSupervisor.liveThread else {
            // A side chat call before its first request: the screenshot
            // waits on the home chat, which its requests never reach, so
            // the call sends the user to type in the chat (issue 3808).
            if voiceBackgroundJobSupervisor.sideChatHome != nil {
                voiceBackgroundJobSupervisor.noteScreenshotInAnotherChat(attachmentURI: screenshot.uri)
            }
            return
        }
        noteScreenshot(screenshot, on: sessionID, toCallIn: thread)
    }

    /// Tells the call attached to `thread` where the screenshot went.
    func noteScreenshot(_ screenshot: Attachment, on sessionID: String, toCallIn thread: VoiceThreadTarget) {
        if thread.owns(sessionID: sessionID) || isOpenChat(thread) {
            voiceBackgroundJobSupervisor.noteScreenshotShared(attachmentURI: screenshot.uri)
        } else {
            // The call's chat couldn't come on screen: its turns can't
            // carry the screenshot, so the call sends the user to it.
            voiceBackgroundJobSupervisor.noteScreenshotInAnotherChat(attachmentURI: screenshot.uri)
        }
    }

    func requestComposerFocus(on sessionID: String) {
        composerFocusRequest = ComposerFocusRequest(sessionID: sessionID)
    }

    /// A composer took the request: it focused, or it belongs to another
    /// chat and dropped it.
    func consumeComposerFocusRequest(_ id: UUID) {
        guard composerFocusRequest?.id == id else { return }
        composerFocusRequest = nil
    }
}
