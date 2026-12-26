//
//  VoiceConversationSheet.swift
//  Conduit
//

import SwiftUI

/// The sheet is deliberately presentation-only. AppState remains responsible
/// for submitting, interrupting, and rendering the associated Hermes turn.
struct VoiceConversationSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var controller: VoiceConversationController
    @ObservedObject var backgroundJobs: VoiceBackgroundJobSupervisor
    let profile: String
    /// The chat the conversation talks in, for V2's call header.
    var chatTitle: String? = nil
    /// Handed to V2's job result sheet, which reads it from the
    /// environment. A plain reference: the sheet never redraws for it.
    var appState: AppState? = nil
    let onClose: () -> Void
    /// One-shot gate armed by a fresh `openVoiceConversation` and consumed
    /// exactly once. A restored suspended conversation deliberately does NOT
    /// auto-listen: the gate stays disarmed even if SwiftUI recreates this
    /// view's identity while the presentation binding survives.
    let shouldAutoListen: () -> Bool
    var startsListening: Bool = true
    /// V2's voice mode menu under the title; nil shows none.
    var modeSwitch: VoiceModeSwitch? = nil
    /// Approvals Hermes' turn waits on, whose cards are in the chat behind
    /// this screen.
    var approvals: [ChatMessage] = []

    @State private var didRequestStart = false
    /// V2 draws the conversation as a call screen, like the live modes.
    @AppStorage(V2ShellPreference.key) private var usesV2 = V2ShellPreference.defaultValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showsTranscript = false
    /// Speaker, during a call from Hermes.
    @ObservedObject private var callSpeaker = VoiceAudioSessionCoordinator.shared.nativeCallSpeaker
    /// When the sheet opened, for V2's call clock.
    @State private var openedAt = Date()
    /// The job whose result V2 shows over the conversation.
    @State private var selectedJob: SelectedJob?
    /// The job chat to open once the result sheet has gone.
    @State private var pendingJobChat: String?
    @Environment(\.openURL) private var openURL

    private struct SelectedJob: Identifiable {
        let id: UUID
    }

    var body: some View {
        Group {
            if usesV2 {
                v2Body
            } else {
                v1Body
            }
        }
        .task {
            guard startsListening, !didRequestStart else { return }
            didRequestStart = true
            guard shouldAutoListen() else { return }
            await controller.startListening()
        }
        .accessibilityElement(children: .contain)
    }

    private var v1Body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                ScrollView {
                    VStack(spacing: 22) {
                        statusCard
                        if !approvals.isEmpty { approvalPanel }
                        conversationCard
                        backgroundJobsCard
                        controlsCard
                        Text("Your conversation also continues in chat. Close ends this voice session.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 18)
                    }
                    .padding(16)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                ConduitSheetHeader(title: AppLocalization.string("Voice conversation", table: .voice), close: close)
            }
        }
    }

    @ViewBuilder
    private var approvalPanel: some View {
        if let appState {
            VoiceApprovalPanel(approvals: approvals)
                .environmentObject(appState)
        }
    }

    private var statusCard: some View {
        ConduitSettingsSection(title: AppLocalization.string("\(profileDisplayName) voice"), symbol: stateSymbol, tint: stateTint) {
            HStack(spacing: 12) {
                Image(systemName: stateSymbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(stateTint)
                    .frame(width: 44, height: 44)
                    .background(stateTint.opacity(0.13), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(statusTitle).scaledFont(.headline)
                    Text(statusDetail).scaledFont(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Voice status: \(statusTitle). \(statusDetail)")
            HStack(spacing: 8) {
                Text("Mic input")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                let meterActive = isInputMeterActive
                VoiceMicrophoneLevelReader(meter: controller.microphoneMeter) { level in
                    VoiceInputLevelMeter(level: meterActive ? level : 0, isActive: meterActive)
                }
                    .frame(height: 20)
                    .accessibilityHint(Text(isInputMeterActive
                        ? AppLocalization.string("Shows audio reaching Conduit while the microphone is live.", table: .voice)
                        : AppLocalization.string("The microphone is not capturing right now.", table: .voice)))
                Spacer(minLength: 0)
            }
            // The microphone and output pickers (issue 2389).
            VoiceCallAudioDeviceButtons()
        }
    }

    private var conversationCard: some View {
        ConduitSettingsSection(title: AppLocalization.string("Conversation"), symbol: "text.bubble", tint: .conduitAura) {
            if controller.conversationTranscript.isEmpty, controller.liveTranscript.isEmpty {
                Text(verbatim: AppLocalization.string("What you and \(botName) say will appear here.", table: .voice))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .accessibilityLabel("No voice conversation messages yet")
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(controller.conversationTranscript) { entry in
                        VoiceConversationTranscriptBubble(entry: entry, botName: botName)
                    }
                    // Words Hermes has heard so far, while the user is
                    // still talking (live speech-to-text).
                    if !controller.liveTranscript.isEmpty {
                        VoiceConversationTranscriptBubble(
                            entry: VoiceConversationTranscriptEntry(speaker: .user, text: controller.liveTranscript),
                            botName: botName
                        )
                        .opacity(0.6)
                        .accessibilityHint("Still listening")
                    }
                }
            }
        }
    }

    private var backgroundJobsCard: some View {
        ConduitSettingsSection(title: AppLocalization.string("Background jobs", table: .voice), symbol: "square.stack.3d.up", tint: .conduitAccent) {
            if backgroundJobs.backgroundJobs.isEmpty {
                Text("Say “background job” and then a task to run it as its own chat while you keep talking.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(backgroundJobs.backgroundJobs.reversed()) { job in
                        HStack(spacing: 10) {
                            Image(systemName: Self.jobSymbol(job.status))
                                .foregroundStyle(Self.jobTint(job.status))
                                .frame(width: 22)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(job.title)
                                    .scaledFont(.subheadline)
                                    .lineLimit(2)
                                Text(Self.jobStatusLabel(job.status))
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                Text("Each job is its own chat in your session list. Say “job status” or “cancel background jobs” at any time.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func jobSymbol(_ status: VoiceBackgroundJob.Status) -> String {
        switch status {
        case .starting, .running: return "hourglass"
        case .needsInput: return "exclamationmark.bubble"
        case .finished: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .cancelled: return "minus.circle"
        }
    }

    private static func jobTint(_ status: VoiceBackgroundJob.Status) -> Color {
        switch status {
        case .starting, .running: return .conduitAccent
        case .needsInput: return .orange
        case .finished: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }

    private static func jobStatusLabel(_ status: VoiceBackgroundJob.Status) -> String {
        switch status {
        case .starting: return AppLocalization.string("Starting")
        case .running: return AppLocalization.string("Running")
        case .needsInput: return AppLocalization.string("Waiting for your input", table: .voice)
        case .finished: return AppLocalization.string("Finished")
        case .failed: return AppLocalization.string("Failed")
        case .cancelled: return AppLocalization.string("Cancelled")
        }
    }

    private var controlsCard: some View {
        ConduitSettingsSection(title: AppLocalization.string("Microphone and audio", table: .voice), symbol: "slider.horizontal.3", tint: .conduitAccent) {
            AdaptiveStack(spacing: 10) {
                if controller.isPushToTalkActive {
                    VoicePushToTalkControl(controller: controller, botName: botName) { cancelling in
                        Label(pushToTalkTitle(cancelling: cancelling), systemImage: pushToTalkSymbol(cancelling: cancelling))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 48)
                            .conduitGlassControl(cornerRadius: 17, tint: controller.isPushToTalkHeld ? .conduitAccent.opacity(0.4) : .conduitAccent.opacity(0.16))
                    }
                } else {
                    Button { microphoneTapped() } label: {
                        Label(microphoneLabel, systemImage: microphoneSymbol)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 48)
                    }
                    .conduitGlassControl(cornerRadius: 17, tint: .conduitAccent.opacity(0.16))
                    .accessibilityHint(microphoneHint)
                    .disabled(controller.state == .transcribing)
                }

                Button { controller.setOutputMuted(!controller.isOutputMuted) } label: {
                    Label(controller.isOutputMuted ? AppLocalization.string("Unmute") : AppLocalization.string("Mute"), systemImage: controller.isOutputMuted ? LiveVoiceCallButton.silencedSymbol : LiveVoiceCallButton.silenceSymbol)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 48)
                }
                .conduitGlassControl(cornerRadius: 17, tint: controller.isOutputMuted ? .orange.opacity(0.18) : .conduitAura.opacity(0.14))
                .accessibilityHint("Mutes assistant audio without changing chat messages")

                if let appState, showsPhoto {
                    VoicePhotoButton(appState: appState) { open in
                        Button(action: open) {
                            Label(AppLocalization.string("Camera"), systemImage: "camera.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6).frame(minHeight: 48)
                        }
                        .conduitGlassControl(cornerRadius: 17, tint: .conduitAura.opacity(0.14))
                        .accessibilityLabel(AppLocalization.string("Take a photo", table: .voice))
                        .accessibilityHint(AppLocalization.string("Adds a photo to the chat for your next question", table: .voice))
                    }
                }

                if callSpeaker.isShown {
                    Button { _ = VoiceAudioSessionCoordinator.shared.setNativeCallSpeaker(!callSpeaker.isOn) } label: {
                        Label(AppLocalization.string("Speaker"), systemImage: "speaker.wave.3.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 48)
                    }
                    .conduitGlassControl(cornerRadius: 17, tint: callSpeaker.isOn ? .conduitAccent.opacity(0.4) : .conduitAura.opacity(0.14))
                    .accessibilityValue(callSpeaker.isOn ? Text("On") : Text("Off"))
                    .accessibilityHint(Text("Plays the call on the loudspeaker"))
                }
            }
            Text(controller.isPushToTalkActive
                ? AppLocalization.string("Hold to talk, let go to send. Close ends the voice session.", table: .voice)
                : AppLocalization.string("Pause only affects the microphone. Close ends the voice session.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The Camera, on a device that has one: the photo waits on the chat
    /// for the next turn (`AppState.addVoicePhoto`).
    private var showsPhoto: Bool { appState != nil && CameraCapture.isAvailable }

    /// Who answers: the call's bot, "Hermes" for the main one unless it was
    /// renamed (issue 5269).
    private var botName: String {
        appState?.profileDisplayName(profile) ?? ProfileAppearanceStore.defaultName
    }

    private var profileDisplayName: String {
        if let appState { return appState.profileDisplayName(profile) }
        return profile == "default" ? AppLocalization.string("Default profile", table: .voice) : profile.replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// Automatic speaker-safe suspension while Hermes audibly speaks on an
    /// open-speaker route: the mic control becomes Interrupt instead of a
    /// pause, so this never reads as a user-selected mic pause. An explicit
    /// user pause keeps precedence — the sheet stays in the paused state,
    /// and its Listen tap routes through `resumeMicrophone`, which acts as
    /// an interrupt while playback is suspended.
    private var isInterruptAvailable: Bool {
        controller.isPlaybackCaptureSuspended && !controller.isMicrophonePaused
    }

    /// The input meter is live exactly when microphone capture is live:
    /// listening, and (on headset routes) the thinking/speaking/muted
    /// windows where barge-in monitoring is actually armed. A user-paused
    /// mic, transcribing, and #146 speaker-safe suspension all read as
    /// inactive/zero — there, the status text explains why (e.g. "Hermes is
    /// speaking / Tap Interrupt to speak."), so a zero meter never implies
    /// malfunction.
    private var isInputMeterActive: Bool {
        guard !controller.isMicrophonePaused, !controller.isPlaybackCaptureSuspended else { return false }
        switch controller.state {
        case .listening, .thinking, .speaking, .muted: return true
        case .idle, .transcribing, .failed: return false
        }
    }

    private var microphoneLabel: String {
        if controller.state == .transcribing { return AppLocalization.string("Transcribing") }
        if isInterruptAvailable { return AppLocalization.string("Interrupt") }
        return microphoneIsActive ? AppLocalization.string("Pause mic", table: .voice) : AppLocalization.string("Listen")
    }

    private var microphoneSymbol: String {
        if controller.state == .transcribing { return "waveform" }
        if isInterruptAvailable { return "stop.fill" }
        return microphoneIsActive ? "mic.slash.fill" : "mic.fill"
    }

    private var microphoneHint: String {
        if isInterruptAvailable { return AppLocalization.string("Stops \(botName) speaking and starts listening right away", table: .voice) }
        return microphoneIsActive ? AppLocalization.string("Pauses microphone capture while keeping the voice session open", table: .voice) : AppLocalization.string("Starts or resumes microphone capture", table: .voice)
    }

    private var microphoneIsActive: Bool {
        guard !controller.isMicrophonePaused else { return false }
        switch controller.state {
        case .listening, .thinking, .speaking, .muted: return true
        case .idle, .transcribing, .failed: return false
        }
    }

    private var statusTitle: String {
        if let title = pushToTalkStatusTitle { return title }
        if isInterruptAvailable { return AppLocalization.string("\(botName) is speaking", table: .voice) }
        if controller.isMicrophonePaused { return AppLocalization.string("Microphone paused", table: .voice) }
        if controller.isSteeringTurn, controller.state == .listening || controller.state == .transcribing {
            return AppLocalization.string("Steering \(botName)", table: .voice)
        }
        switch controller.state {
        case .idle: return AppLocalization.string("Ready to listen", table: .voice)
        case .listening: return AppLocalization.string("Listening")
        case .transcribing: return AppLocalization.string("Transcribing")
        case .thinking: return AppLocalization.string("\(botName) is thinking", table: .voice)
        case .speaking: return AppLocalization.string("\(botName) is speaking", table: .voice)
        case .muted: return AppLocalization.string("Assistant audio muted", table: .voice)
        case .failed: return AppLocalization.string("Voice needs attention", table: .voice)
        }
    }

    private var statusDetail: String {
        if let detail = pushToTalkStatusDetail { return detail }
        if isInterruptAvailable { return AppLocalization.string("Tap Interrupt to speak.", table: .voice) }
        if controller.isMicrophonePaused { return AppLocalization.string("Tap Listen when you are ready to resume.", table: .voice) }
        if controller.isSteeringTurn, controller.state == .listening || controller.state == .transcribing {
            return AppLocalization.string("\(botName) keeps working with your words added.", table: .voice)
        }
        switch controller.state {
        case .idle: return AppLocalization.string("Tap Listen when you are ready.", table: .voice)
        case .listening: return AppLocalization.string("Pause the microphone whenever you need a break.", table: .voice)
        case .transcribing: return AppLocalization.string("Sending your speech to Hermes.", table: .voice)
        case .thinking: return AppLocalization.string("Speak to steer \(botName) without stopping the work.", table: .voice)
        case .speaking: return AppLocalization.string("Speak over \(botName) to start a new turn.", table: .voice)
        case .muted: return AppLocalization.string("Assistant text is still continuing in chat.", table: .voice)
        case .failed(let detail): return detail
        }
    }

    private var stateSymbol: String {
        if controller.isMicrophonePaused { return "mic.slash" }
        switch controller.state {
        case .idle: return "mic"
        case .listening: return "waveform"
        case .transcribing: return "text.badge.checkmark"
        case .thinking: return "ellipsis.message"
        case .speaking: return "speaker.wave.3"
        case .muted: return "speaker.slash"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var stateTint: Color {
        if controller.isMicrophonePaused { return .orange }
        switch controller.state {
        case .failed: return .red
        case .muted: return .orange
        case .listening, .speaking: return .conduitAccent
        default: return .conduitAura
        }
    }

    // MARK: Push to talk

    private func pushToTalkTitle(cancelling: Bool) -> String {
        if controller.state == .transcribing { return AppLocalization.string("Transcribing") }
        guard controller.isPushToTalkHeld else { return AppLocalization.string("Hold to talk", table: .voice) }
        return cancelling ? AppLocalization.string("Let go to cancel", table: .voice) : AppLocalization.string("Let go to send", table: .voice)
    }

    private func pushToTalkSymbol(cancelling: Bool) -> String {
        if controller.state == .transcribing { return "waveform" }
        guard controller.isPushToTalkHeld else { return "mic.fill" }
        return cancelling ? "xmark" : "waveform"
    }

    /// Push to talk's status line; nil keeps the hands-free one.
    private var pushToTalkStatusTitle: String? {
        guard controller.isPushToTalkActive else { return nil }
        if controller.isPushToTalkHeld, controller.state == .listening {
            return controller.isSteeringTurn
                ? AppLocalization.string("Steering \(botName)", table: .voice)
                : AppLocalization.string("Listening… let go to send", table: .voice)
        }
        if controller.state == .idle { return AppLocalization.string("Hold to talk", table: .voice) }
        return nil
    }

    private var pushToTalkStatusDetail: String? {
        guard controller.isPushToTalkActive else { return nil }
        if controller.isPushToTalkHeld, controller.state == .listening {
            return AppLocalization.string("Slide away before letting go to cancel.", table: .voice)
        }
        if isInterruptAvailable || controller.state == .speaking {
            return AppLocalization.string("Hold to talk over \(botName).", table: .voice)
        }
        switch controller.state {
        case .idle: return AppLocalization.string("Hold the button while you speak, then let go to send.", table: .voice)
        case .thinking, .muted:
            return controller.canPushToTalkNow
                ? AppLocalization.string("Hold to talk to steer \(botName) without stopping the work.", table: .voice)
                : AppLocalization.string("Hold to talk once \(botName) answers.", table: .voice)
        default: return nil
        }
    }

    private func microphoneTapped() {
        if isInterruptAvailable {
            Task { await controller.interruptAssistantPlayback() }
        } else if microphoneIsActive {
            controller.pauseMicrophone()
        } else {
            Task { await controller.resumeMicrophone() }
        }
    }

    private func close() {
        onClose()
    }
}

// MARK: - V2

/// V2 draws classic voice as the live modes' call screen: the last two
/// lines large at the top, thirty level bars that rise with the microphone,
/// the state under them, and the round controls with End in red. Closing
/// still ends the conversation: classic voice doesn't minimise.
extension VoiceConversationSheet {
    fileprivate var v2Body: some View {
        ZStack {
            ConduitBackdrop()
            VStack(spacing: 0) {
                v2Header
                if showsTranscript {
                    v2TranscriptList
                } else if dynamicTypeSize >= .xxLarge {
                    // Large text can outgrow a small screen.
                    ScrollView { v2Stage }
                        .scrollBounceBehavior(.basedOnSize)
                } else {
                    v2Stage
                }
                if !approvals.isEmpty {
                    approvalPanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                v2Controls
            }
            // A wide window keeps the call to a readable column.
            .readableContentWidth(ReadableWidth.call)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showsTranscript)
        // VoiceOver hears the conversation change state, not every word.
        .onChange(of: callPhase) { _, _ in
            AccessibilityNotification.Announcement(statusTitle).post()
        }
        .sheet(item: $selectedJob, onDismiss: {
            // Leaving for the job's chat ends the voice conversation, as
            // closing it does.
            guard let chatID = pendingJobChat else { return }
            pendingJobChat = nil
            close()
            openURL(ConduitAppLink.session(id: chatID).url)
        }) { selected in
            if let appState {
                LiveVoiceJobResultSheet(jobs: backgroundJobs, jobID: selected.id) { chatID in
                    pendingJobChat = chatID
                    selectedJob = nil
                }
                .environmentObject(appState)
                .foldAwareDetents([.medium, .large])
            }
        }
    }

    /// The conversation as the call screen's bars draw it.
    fileprivate var callPhase: LiveVoiceCallPhase {
        if controller.isMicrophonePaused { return .muted }
        switch controller.state {
        case .idle: return .idle
        case .listening: return .listening
        // Working: a slow blue, like a call connecting.
        case .transcribing, .thinking: return .connecting
        case .speaking: return .speaking
        case .muted: return .muted
        case .failed: return .failed
        }
    }

    private var v2Title: String {
        let title = chatTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? AppLocalization.string("Voice conversation", table: .voice) : title
    }

    private func v2Subtitle(at now: Date) -> String {
        // The mode menu under the title names the mode.
        let mode = modeSwitch == nil ? AppLocalization.string("Classic voice") : nil
        return [profileDisplayName, mode, V2CallHeaderTitle.clock(max(0, now.timeIntervalSince(openedAt)))]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var v2Header: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .scaledFont(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .conduitGlassControl(cornerRadius: 22)
            .accessibilityLabel(Text("Close"))
            // Unlike a live call's chevron, this ends the conversation.
            .accessibilityHint(Text("Your conversation also continues in chat. Close ends this voice session."))

            VStack(spacing: 6) {
                VStack(spacing: 2) {
                    Text(verbatim: v2Title)
                        .scaledFont(.headline)
                        .lineLimit(1)
                        // VoiceOver hears the profile and mode, not the clock.
                        .accessibilityValue(Text(verbatim: "\(profileDisplayName), \(modeSwitch?.current.title ?? AppLocalization.string("Classic voice"))"))
                    TimelineView(ConduitTickSchedule(interval: 1)) { context in
                        Text(verbatim: v2Subtitle(at: context.date))
                            .scaledFont(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                // Its own element: a header read as one would swallow it.
                if let modeSwitch {
                    VoiceModeCapsule(modeSwitch: modeSwitch)
                }
                // The microphone and output pickers (issue 2389).
                VoiceCallAudioDeviceButtons()
            }
            .frame(maxWidth: .infinity)

            // Balances the close button so the title stays centred.
            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    /// The last two lines said, as the live calls caption them.
    private var v2CaptionLines: [VoiceConversationTranscriptEntry] {
        LiveVoiceCallSheet.captionLines(from: controller.conversationTranscript)
    }

    private func v2Label(for entry: VoiceConversationTranscriptEntry) -> String {
        entry.speaker == .user
            ? AppLocalization.string("You: \(entry.text)")
            : "\(botName): \(entry.text)"
    }

    private var v2Stage: some View {
        VStack(spacing: 0) {
            V2CallCaptions(
                lines: v2CaptionLines,
                pending: controller.liveTranscript.isEmpty ? nil : controller.liveTranscript,
                label: v2Label(for:)
            )
            .padding(.horizontal, 24)
            .padding(.top, 20)
            Spacer(minLength: 16)
            let meterActive = isInputMeterActive
            // The call's bot's pet, small over the bars, acting the call.
            BotPetMark(profile: profile, pose: PetPose(call: callPhase), height: 40)
            VoiceMicrophoneLevelReader(meter: controller.microphoneMeter) { level in
                V2CallLevelBars(
                    phase: callPhase,
                    inputFraction: meterActive ? VoiceLevelMeterMath.displayFraction(forLevel: level) : nil
                )
            }
            .frame(height: 96)
            .padding(.horizontal, 28)
            .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(statusTitle)
                    .scaledFont(.headline)
                    .foregroundStyle(.secondary)
                Text(statusDetail)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 16)
            v2JobStrip
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
        }
        .transition(.opacity)
    }

    /// The newest background job, with how many more there are.
    @ViewBuilder
    private var v2JobStrip: some View {
        let jobs = backgroundJobs.backgroundJobs
        if let latest = jobs.last {
            VStack(spacing: 6) {
                LiveVoiceJobCard(job: latest) { selectJob(latest.id) }
                if jobs.count > 1 {
                    Text("\(jobs.count - 1) more in the transcript")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func selectJob(_ id: UUID) {
        // Without the app state the result sheet can't open; the
        // transcript lists every job instead.
        if appState == nil {
            showsTranscript = true
        } else {
            selectedJob = SelectedJob(id: id)
        }
    }

    private var v2TranscriptList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if controller.conversationTranscript.isEmpty, controller.liveTranscript.isEmpty {
                    Text(verbatim: AppLocalization.string("What you and \(botName) say will appear here.", table: .voice))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                }
                ForEach(controller.conversationTranscript) { entry in
                    VoiceConversationTranscriptBubble(entry: entry, botName: botName)
                }
                if !controller.liveTranscript.isEmpty {
                    VoiceConversationTranscriptBubble(
                        entry: VoiceConversationTranscriptEntry(speaker: .user, text: controller.liveTranscript),
                        botName: botName
                    )
                    .opacity(0.6)
                    .accessibilityHint("Still listening")
                }
                ForEach(backgroundJobs.backgroundJobs) { job in
                    LiveVoiceJobCard(job: job) { selectJob(job.id) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .defaultScrollAnchor(.bottom)
        .transition(.opacity)
    }

    private var v2Controls: some View {
        HStack(alignment: .top, spacing: 0) {
            if controller.isPushToTalkActive {
                VoicePushToTalkControl(controller: controller, botName: botName) { cancelling in
                    LiveVoiceCallButtonFace(
                        symbol: pushToTalkSymbol(cancelling: cancelling),
                        title: pushToTalkTitle(cancelling: cancelling),
                        style: controller.isPushToTalkHeld ? (cancelling ? .destructive : .selected) : .normal
                    )
                }
            } else {
                LiveVoiceCallButton(
                    symbol: microphoneSymbol,
                    title: microphoneLabel,
                    style: controller.isMicrophonePaused ? .selected : .normal,
                    voiceOverHint: microphoneHint,
                    action: microphoneTapped
                )
                .disabled(controller.state == .transcribing)
            }
            if callSpeaker.isShown {
                NativeCallSpeakerButton(speaker: callSpeaker)
            }
            LiveVoiceCallButton(
                symbol: controller.isOutputMuted ? LiveVoiceCallButton.silencedSymbol : LiveVoiceCallButton.silenceSymbol,
                title: controller.isOutputMuted ? AppLocalization.string("Sound on", table: .voice) : AppLocalization.string("Silence", table: .voice),
                style: controller.isOutputMuted ? .selected : .normal,
                voiceOverLabel: controller.isOutputMuted
                    ? AppLocalization.string("Turn the assistant's sound back on", table: .voice)
                    : AppLocalization.string("Silence the assistant", table: .voice),
                action: { controller.setOutputMuted(!controller.isOutputMuted) }
            )
            if let appState, showsPhoto {
                LiveVoiceCallPhotoButton(appState: appState)
            }
            LiveVoiceCallButton(
                symbol: "text.bubble.fill",
                title: AppLocalization.string("Transcript", table: .voice),
                style: showsTranscript ? .selected : .normal,
                action: { showsTranscript.toggle() }
            )
            .accessibilityAddTraits(showsTranscript ? .isSelected : [])
            LiveVoiceCallButton(
                symbol: "phone.down.fill",
                title: AppLocalization.string("End"),
                style: .destructive,
                voiceOverLabel: AppLocalization.string("End call"),
                voiceOverHint: AppLocalization.string("Hangs up the call", table: .voice),
                action: close
            )
        }
        .frame(maxWidth: .infinity)
        // Microphone, Silence, Transcript, End, the Camera, and Speaker in a call.
        .modifier(LiveVoiceCallButtonRowFit(slots: 4 + (callSpeaker.isShown ? 1 : 0) + (showsPhoto ? 1 : 0)))
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

/// Classic voice's push-to-talk button (#886): press and hold to listen,
/// let go to send, slide away before letting go to cancel. VoiceOver
/// double-taps once to start talking and again to send.
struct VoicePushToTalkControl<Face: View>: View {
    @ObservedObject var controller: VoiceConversationController
    /// Who the call is with, for VoiceOver.
    let botName: String
    /// Draws the button; true while a slide away would cancel.
    @ViewBuilder let face: (_ cancelling: Bool) -> Face

    @Environment(\.scenePhase) private var scenePhase
    @State private var isPressed = false
    @State private var isCancelling = false
    /// This touch already started a turn: a turn the controller ends under
    /// the finger (a failed listen, teardown) isn't restarted by it.
    @State private var claimedThisTouch = false
    /// Where the finger was when the press was taken, for the cancel slide.
    @State private var pressOrigin = CGSize.zero

    /// How far a finger slides off the button before letting go cancels.
    static var cancelDistance: CGFloat { 72 }

    var body: some View {
        // Never disabled while transcribing: that would cancel a finger
        // still down after the length cap sent, and its release with it.
        // A press then is refused by the controller instead.
        face(isCancelling)
            .opacity(controller.state == .transcribing ? 0.4 : 1)
            .scaleEffect(isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: isPressed)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // A press that can't start yet (Hermes is answering)
                        // is retried as the finger moves, without feedback.
                        if !isPressed, !claimedThisTouch, controller.pressPushToTalk() {
                            isPressed = true
                            claimedThisTouch = true
                            pressOrigin = value.translation
                            Haptics.medium()
                            announceListening()
                        }
                        // Once sent (the length cap), letting go can't cancel.
                        guard isPressed, controller.state == .listening else { return }
                        let slide = CGSize(
                            width: value.translation.width - pressOrigin.width,
                            height: value.translation.height - pressOrigin.height
                        )
                        let cancelling = hypot(slide.width, slide.height) > Self.cancelDistance
                        if cancelling != isCancelling {
                            isCancelling = cancelling
                            Haptics.selection()
                            AccessibilityNotification.Announcement(cancelling
                                ? AppLocalization.string("Let go to cancel", table: .voice)
                                : AppLocalization.string("Let go to send", table: .voice)).post()
                        }
                    }
                    .onEnded { _ in
                        claimedThisTouch = false
                        guard isPressed else { return }
                        let send = !isCancelling
                        isPressed = false
                        isCancelling = false
                        // Feedback only when the release ends a hold.
                        guard controller.isPushToTalkHeld else { return }
                        controller.endPushToTalk(send: send)
                        if send { Haptics.light() } else { Haptics.warning() }
                    }
            )
            // The controller ended the turn under the finger: the button
            // stops looking pressed.
            .onChange(of: controller.isPushToTalkHeld) { _, held in
                if !held, isPressed {
                    isPressed = false
                    isCancelling = false
                }
            }
            // A sheet closing under a held finger, or a touch the system
            // takes away (a call, the app switcher), never sends.
            .onDisappear { cancelHeldPress() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { cancelHeldPress() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(verbatim: accessibilityTitle))
            .accessibilityHint(Text(verbatim: controller.isPushToTalkHeld
                ? AppLocalization.string("Sends what you said to \(botName)", table: .voice)
                : AppLocalization.string("Listens until you double-tap again to send", table: .voice)))
            .accessibilityAction {
                if controller.isPushToTalkHeld {
                    controller.endPushToTalk(send: true, minimumHold: false)
                } else if controller.pressPushToTalk() {
                    announceListening()
                }
            }
            .accessibilityActions {
                if controller.isPushToTalkHeld {
                    Button(AppLocalization.string("Cancel")) {
                        controller.endPushToTalk(send: false)
                    }
                }
            }
    }

    private var accessibilityTitle: String {
        if controller.state == .transcribing { return AppLocalization.string("Transcribing") }
        guard controller.isPushToTalkHeld else { return AppLocalization.string("Start talking", table: .voice) }
        return isCancelling ? AppLocalization.string("Let go to cancel", table: .voice) : AppLocalization.string("Send")
    }

    private func announceListening() {
        AccessibilityNotification.Announcement(AppLocalization.string("Listening")).post()
    }

    private func cancelHeldPress() {
        // The touch is gone: the next one may start a turn.
        claimedThisTouch = false
        guard isPressed else { return }
        isPressed = false
        isCancelling = false
        controller.endPushToTalk(send: false)
    }
}

private struct VoiceConversationTranscriptBubble: View {
    let entry: VoiceConversationTranscriptEntry
    let botName: String

    private var isUser: Bool { entry.speaker == .user }
    /// Hermes' `@session:<id>` chat links read as the chat's name; the reply
    /// in the chat links them.
    private var shownText: String { isUser ? entry.text : HermesSessionReference.plain(entry.text) }

    var body: some View {
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            Text(isUser ? AppLocalization.string("You") : botName)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(shownText)
                .scaledFont(.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .multilineTextAlignment(isUser ? .trailing : .leading)
        }
        .frame(maxWidth: 300, alignment: isUser ? .trailing : .leading)
        .padding(12)
        .background((isUser ? Color.conduitAccent : Color.conduitAura).opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isUser ? AppLocalization.string("You") : botName): \(shownText)")
    }
}

/// An approval, question or input request Hermes' turn waits on, on the
/// Classic voice screen: its card is in the chat behind it, and the
/// conversation sits on Thinking until it is answered. The same card as the
/// chat's, so a tap here answers it the same way; a spoken yes or no, or the
/// answer, also does for an approval or question, never for an input
/// request.
struct VoiceApprovalPanel: View {
    @EnvironmentObject private var appState: AppState
    let approvals: [ChatMessage]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            // The oldest first: Hermes asks one at a time.
            if let message = approvals.first {
                ChatWaitingCard(message: message)
                    .chatRows()
                    .environment(\.isInSheetOverChat, true)
                .id(message.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: approvals.first?.id)
    }
}

/// The card of a message Hermes' turn waits on, drawn outside the
/// transcript: the voice screens' panel and a chat's deck under a Duo's
/// crease (ChatFoldDeck). The chat's own card, so a tap answers it the
/// same way.
struct ChatWaitingCard: View {
    let message: ChatMessage

    var body: some View {
        if message.clarify != nil {
            ClarifyCard(message: message)
        } else if message.inputPrompt != nil {
            InputPromptCard(message: message)
        } else if message.connection != nil {
            ConnectionCard(message: message)
        } else {
            ApprovalCard(message: message)
        }
    }
}

/// Draws `content` with the classic voice meter's level, so a tick
/// re-renders only it, not the sheet around it (issue 1970).
struct VoiceMicrophoneLevelReader<Content: View>: View {
    @ObservedObject var meter: VoiceMicrophoneMeter
    @ViewBuilder let content: (Float) -> Content

    var body: some View { content(meter.level) }
}
