//
//  LiveVoiceCallSheet.swift
//  Conduit
//
//  The expanded sheet every live voice engine shares: a call screen with an
//  orb that moves with the call's phase, the last lines as captions, and a
//  row of round controls with hang-up next to mute, in the minimised bar's
//  order. The chevron (or a swipe down) minimises; End hangs up.
//

import SwiftUI
import UIKit

/// What the call is doing, as the sheet draws it.
enum LiveVoiceCallPhase: Equatable {
    case idle
    case connecting
    case listening
    case speaking
    case muted
    case ending
    case failed
}

struct LiveVoiceCallSheet: View {
    let title: String
    /// Who pays for the call, under the title for as long as it runs (a
    /// GPT-Live call's ChatGPT plan or API key). Nil shows nothing.
    var billingBadge: GPTLiveBilling? = nil
    let phase: LiveVoiceCallPhase
    /// Up before its call opens, for a widget's Talk or Siri waiting on
    /// Hermes. There is no call yet to minimise: Close hangs up, as End
    /// does, and the screen doesn't swipe away.
    var waitsToStart = false
    let statusText: String
    var note: String?
    let transcript: [VoiceConversationTranscriptEntry]
    /// The VoiceOver label for one of the assistant's lines.
    let assistantLabel: (String) -> String
    /// Observed only by the small views that show the attached chat, so job
    /// progress doesn't redraw the whole call.
    let jobs: VoiceBackgroundJobSupervisor
    /// Handed to the job and screen-card sheets, which read it from the
    /// environment. A plain reference, not an observed one: the call never
    /// redraws for app-wide state changes.
    let appState: AppState
    let isMicrophoneMuted: Bool
    /// The assistant's voice is silenced (#487); the call carries on.
    let isSpeakerMuted: Bool
    let canMute: Bool
    let canInterrupt: Bool
    let onToggleMute: () -> Void
    let onToggleSpeaker: () -> Void
    /// Nil for an engine that is only interrupted by speaking over it: the
    /// sheet then has no Interrupt button.
    var onInterrupt: (() -> Void)?
    /// Shows the Camera, which puts a photo on the call's chat
    /// (`AppState.addVoicePhoto`).
    var showsCamera = false
    /// 1 fps live camera video controller for vision-capable Local Live calls.
    var liveVideo: LocalLiveVideoController? = nil
    /// A Local Live call's requests for a picture; nil in the other modes.
    var photoRequests: LocalLivePhotoRequests? = nil
    let onEnd: () -> Void
    let onRetry: () -> Void
    /// The voice mode menu under the title, and Switch voice on a failed
    /// call; nil shows neither.
    var modeSwitch: VoiceModeSwitch? = nil
    /// The mode whose provider the user hasn't allowed yet (#827): the
    /// screen asks in place of the call until they answer.
    var consent: LiveVoiceModeName? = nil
    /// Allow on that question.
    var onAllowConsent: () -> Void = {}
    /// Not Now on that question: returns to the prior mode when switched from
    /// another call (#5185); nil falls back to `onEnd`.
    var onDeclineConsent: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    /// Speaker, during a call from Hermes.
    @ObservedObject private var callSpeaker = VoiceAudioSessionCoordinator.shared.nativeCallSpeaker
    @State private var showsTranscript = false
    /// V2 draws the call as level bars and large captions instead of the orb.
    @AppStorage(V2ShellPreference.key) private var usesV2 = V2ShellPreference.defaultValue
    @State private var selection: Selection?
    /// The job chat to open once the result sheet has gone, so the call
    /// sheet isn't dismissed while its child is still animating out.
    @State private var pendingJobChat: String?
    /// The pending job chat's own profile; nil is the call's.
    @State private var pendingJobProfile: String?
    /// The cards that opened by themselves, so each opens only once.
    @State private var autoOpenedCardIDs: Set<UUID> = []
    /// Whether what's open opened by itself, so a newer card may replace it.
    @State private var selectionIsAutomatic = false
    /// Transient banner for the Ask First toggle, rendered inline below the
    /// header so it never collides with audio route pills or captions.
    @State private var askFirstCaption: String?

    /// What the sheet over the call shows.
    private enum Selection: Identifiable {
        case job(UUID)
        case screen(VoiceScreenCard, identity: UUID)

        /// A live card keeps its sheet open as it's brought up to date.
        var id: String {
            switch self {
            case .job(let id): return "job-\(id)"
            case .screen(_, let identity):
                return "screen-\(identity)"
            }
        }
    }

    /// How recent a card must be to open by itself, so reopening a
    /// minimised call doesn't bring back an old one.
    private static let screenCardFreshness: TimeInterval = 5

    var body: some View {
        ZStack {
            ConduitBackdrop()
            VStack(spacing: 0) {
                header
                if isMinimisable, consent == nil, let askFirstCaption {
                    LiveVoiceAskFirstBanner(text: askFirstCaption)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(.opacity)
                }
                if let consent {
                    LiveVoiceConsentPanel(mode: consent, onAllow: onAllowConsent, onNotNow: onDeclineConsent ?? onEnd)
                        .frame(maxHeight: .infinity)
                } else if showsTranscript {
                    transcriptList
                } else if usesV2 {
                    v2Stage
                } else if dynamicTypeSize >= .xxLarge {
                    // Large text can outgrow a small screen.
                    ScrollView { stage }
                        .scrollBounceBehavior(.basedOnSize)
                } else {
                    stage
                }
                if consent == nil {
                    controls
                }
            }
            // A wide window keeps the call to a readable column.
            .readableContentWidth(ReadableWidth.call)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showsTranscript)
        .interactiveDismissDisabled(waitsToStart)
        .sheet(item: $selection, onDismiss: {
            // Leaving for the job's chat minimises the call.
            guard let chatID = pendingJobChat else { return }
            pendingJobChat = nil
            let profile = pendingJobProfile
            pendingJobProfile = nil
            dismiss()
            openURL(appState.callChatLink(ConduitAppLink.session(id: chatID, profile: profile)).url)
        }) { selected in
            Group {
                switch selected {
                case .job(let jobID):
                    LiveVoiceJobResultSheet(jobs: jobs, jobID: jobID) { chatID in
                        pendingJobChat = chatID
                        // A job naming no profile is the call's.
                        pendingJobProfile = jobs.jobs.first { $0.id == jobID }?.profile ?? appState.voiceCallProfile
                        selection = nil
                    }
                case .screen(let card, _):
                    LiveVoiceScreenCardSheet(card: card)
                }
            }
            .environmentObject(appState)
            .foldAwareDetents([.medium, .large])
        }
        .onReceive(jobs.$screenCards) { cards in
            showNewScreenCard(cards)
        }
    }

    /// Nothing is open, or only a card that opened by itself: what the
    /// user opened stays until they close it.
    private var canReplaceSelection: Bool {
        selection == nil || selectionIsAutomatic
    }

    private func selectJob(_ jobID: UUID) {
        selectionIsAutomatic = false
        selection = .job(jobID)
    }

    private func selectScreen(_ card: VoiceScreenCard) {
        selectionIsAutomatic = false
        selection = .screen(card, identity: card.id)
    }

    /// Opens what the voice model just put on screen; the model tells the
    /// user it's there. Something the user opened, or a chat being opened,
    /// isn't replaced: the card waits in the strip and the transcript.
    private func showNewScreenCard(_ cards: [VoiceScreenCard]) {
        // An open live card follows its updates, whoever opened it.
        if case .screen(let open, let identity) = selection, let card = cards.last, card.id != open.id,
           card.callAnchor.callID == jobs.liveCallID, open.isUpdated(by: card) {
            autoOpenedCardIDs.insert(card.id)
            selection = .screen(card, identity: identity)
            return
        }
        guard let card = cards.last,
              pendingJobChat == nil,
              canReplaceSelection,
              // Not over a photo request that waits on the user.
              photoRequests?.request == nil,
              card.callAnchor.callID == jobs.liveCallID,
              !autoOpenedCardIDs.contains(card.id),
              Date().timeIntervalSince(card.shownAt) < Self.screenCardFreshness else { return }
        autoOpenedCardIDs.insert(card.id)
        selectionIsAutomatic = true
        selection = .screen(card, identity: card.id)
    }

    /// Only a running call minimises; dismissing any other closes it.
    private var isMinimisable: Bool {
        guard !waitsToStart else { return false }
        switch phase {
        case .idle, .failed: return false
        case .connecting, .listening, .speaking, .muted, .ending: return true
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 8) {
            // Room between the chat link and the buttons beside it, so a tap
            // meant for the chat doesn't minimise or close the call (#698).
            HStack(spacing: dynamicTypeSize.isAccessibilitySize ? 12 : 24) {
                Button {
                    // The sheet's dismissal minimises a running call; a waiting
                    // one hangs up.
                    if waitsToStart { onEnd() } else { dismiss() }
                } label: {
                    Image(systemName: isMinimisable ? "chevron.down" : "xmark")
                        .scaledFont(.body.weight(.semibold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .conduitGlassControl(cornerRadius: 22)
                .accessibilityShowsLargeContentViewer {
                    Label {
                        isMinimisable ? Text("Minimise call") : Text("Close")
                    } icon: {
                        Image(systemName: isMinimisable ? "chevron.down" : "xmark")
                    }
                }
                // A call that isn't running closes instead of minimising.
                .accessibilityLabel(isMinimisable ? Text("Minimise call") : Text("Close"))

                VStack(spacing: 6) {
                    VStack(spacing: 2) {
                        if usesV2 {
                            V2CallHeaderTitle(
                                jobs: jobs,
                                // The mode menu under the title names the engine.
                                engine: modeSwitch == nil ? title : "",
                                profile: appState.profileDisplayName(appState.liveCallHeaderProfile),
                                onOpenChat: openAttachedChat
                            )
                        } else {
                            Text(verbatim: title)
                                .scaledFont(.headline)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                                .multilineTextAlignment(.center)
                        }
                        if let billingBadge {
                            LiveVoiceBillingBadge(billing: billingBadge)
                                // The chat link's tap area reaches under the badge.
                                .allowsHitTesting(false)
                        }
                        if !usesV2 {
                            LiveVoiceCallThreadLabel(jobs: jobs, onOpenChat: openAttachedChat)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    if !dynamicTypeSize.isAccessibilitySize {
                        headerPickers
                    }
                }
                .frame(maxWidth: .infinity)

                if isMinimisable, consent == nil {
                    LiveVoiceAskFirstButton(jobs: jobs, caption: $askFirstCaption)
                } else {
                    // Balances the chevron so the title stays centred.
                    Color.clear.frame(width: 44, height: 44)
                }
            }
            if dynamicTypeSize.isAccessibilitySize {
                headerPickers
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    @ViewBuilder
    private var headerPickers: some View {
        // Its own element: a header read as one would swallow it.
        if let modeSwitch {
            VoiceModeCapsule(modeSwitch: modeSwitch)
        }
        // The microphone and output pickers (issue 2389).
        VoiceCallAudioDeviceButtons()
    }

    /// The chat name in the header opens the chat the call works in. The
    /// call goes on minimised, as it does when a job's chat opens.
    private func openAttachedChat(_ link: ConduitAppLink) {
        dismiss()
        // On the call's own profile, which may not be the one on screen.
        openURL(appState.callChatLink(link).url)
    }

    // MARK: Stage

    private var stage: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 12)
            LiveVoiceOrb(phase: phase)
                // Shrinks to make room when large text needs the height.
                .frame(minWidth: 88, maxWidth: 184, minHeight: 88, maxHeight: 184)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(statusText)
                    .scaledFont(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if let note {
                    Text(note)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 24)
            .accessibilityElement(children: .combine)
            if let liveVideo {
                LocalLiveVideoPreviewCard(controller: liveVideo)
                    .padding(.horizontal, 24)
            }
            if let photoRequests {
                LocalLivePhotoRequestPanel(requests: photoRequests, liveVideo: liveVideo, appState: appState)
                    .padding(.horizontal, 24)
            }
            Spacer(minLength: 12)
            LiveVoiceQuickHint(jobs: jobs)
                .padding(.horizontal, 24)
            LiveVoiceWaitingPanel(jobs: jobs)
                .environmentObject(appState)
                .padding(.horizontal, 24)
            LiveVoiceCallJobStrip(jobs: jobs, onSelectJob: selectJob, onSelectScreen: selectScreen)
                .padding(.horizontal, 24)
            captions
        }
        .transition(.opacity)
    }

    /// V2: the last two lines large at the top, thirty level bars in the
    /// call's colour over a breathing glow, and the state under them.
    private var v2Stage: some View {
        VStack(spacing: 0) {
            if dynamicTypeSize >= .xxLarge {
                // At large text sizes, captions scroll inside their own region
                // so the level bars and status label stay visible and unclipped.
                ScrollView {
                    v2Captions
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.bottom)
                .padding(.top, 6)
                .frame(minHeight: 72, maxHeight: .infinity)
            } else {
                v2Captions
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                Spacer(minLength: 16)
            }
            VStack(spacing: 0) {
                // The call's bot's pet, small over the bars, acting the call,
                // read from the call's own dashboard while another one shows.
                BotPetMark(profile: appState.liveCallHeaderProfile, dashboard: appState.callDashboardOffScreen,
                           pose: PetPose(call: phase), height: 40)
                V2CallLevelBars(phase: phase)
                    .frame(height: dynamicTypeSize.isAccessibilitySize ? 64 : 96)
                    .padding(.horizontal, 28)
                    .accessibilityHidden(true)
                VStack(spacing: 6) {
                    Text(statusText)
                        .scaledFont(.headline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note {
                        Text(note)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, dynamicTypeSize.isAccessibilitySize ? 10 : 18)
                .accessibilityElement(children: .combine)
            }
            .layoutPriority(1)
            if let liveVideo {
                LocalLiveVideoPreviewCard(controller: liveVideo)
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
            }
            if let photoRequests {
                LocalLivePhotoRequestPanel(requests: photoRequests, liveVideo: liveVideo, appState: appState)
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
            }
            Spacer(minLength: dynamicTypeSize.isAccessibilitySize ? 8 : 16)
            LiveVoiceQuickHint(jobs: jobs)
                .padding(.horizontal, 24)
            LiveVoiceWaitingPanel(jobs: jobs, scrollsWhenTall: dynamicTypeSize >= .xxLarge)
                .environmentObject(appState)
                .padding(.horizontal, 24)
            LiveVoiceCallJobStrip(jobs: jobs, onSelectJob: selectJob, onSelectScreen: selectScreen)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
        }
        .transition(.opacity)
    }

    private var v2Captions: some View {
        V2CallCaptions(lines: Self.captionLines(from: transcript), label: label(for:))
    }

    private var captions: some View {
        let lines = Self.captionLines(from: transcript)
        return VStack(spacing: 8) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, entry in
                let isLatest = index == lines.count - 1
                Text(entry.text)
                    .scaledFont(isLatest ? .body : .subheadline)
                    .foregroundStyle(isLatest ? Color.primary : Color.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(isLatest ? 4 : 2)
                    .truncationMode(.head)
                    .accessibilityLabel(label(for: entry))
            }
        }
        // Room for the first lines is kept from the start, so the orb
        // doesn't jump when speech arrives.
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .bottom)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: lines.map(\.id))
    }

    /// The captions under the orb: the last two lines said.
    static func captionLines(from transcript: [VoiceConversationTranscriptEntry]) -> [VoiceConversationTranscriptEntry] {
        transcript.suffix(2).map(captionLine)
    }

    /// A reply as its caption shows it: Hermes' `@session:<id>` chat links
    /// read as the chat's name, and Markdown marks drop ("**Québec**" reads
    /// "Québec").
    /// The links go first, so one written as inline code stays as written.
    /// What the user said shows as heard.
    static func captionLine(_ entry: VoiceConversationTranscriptEntry) -> VoiceConversationTranscriptEntry {
        guard entry.speaker == .assistant else { return entry }
        var line = entry
        line.text = PreviewText.plain(HermesSessionReference.plain(entry.text))
        return line
    }

    // MARK: Transcript

    private var transcriptList: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                LiveVoiceOrb(phase: phase, animates: false)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusText)
                        .scaledFont(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let note {
                        Text(note)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .accessibilityElement(children: .combine)

            // The model waits on it here too.
            if let photoRequests {
                LocalLivePhotoRequestPanel(requests: photoRequests, liveVideo: liveVideo, appState: appState)
                    .padding(.horizontal, 16)
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    if transcript.isEmpty {
                        Text("What you and the assistant say will appear here.")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }
                    LiveVoiceCallTimeline(
                        transcript: transcript,
                        jobs: jobs,
                        line: { entry in LiveVoiceTranscriptBubble(entry: entry, label: label(for: entry)) },
                        onSelectJob: selectJob,
                        onSelectScreen: selectScreen
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
        }
        .transition(.opacity)
    }

    private func label(for entry: VoiceConversationTranscriptEntry) -> String {
        entry.speaker == .user
            ? AppLocalization.string("You: \(entry.text)")
            : assistantLabel(entry.text)
    }

    // MARK: Controls

    private var controls: some View {
        HStack(alignment: .top, spacing: 0) {
            if phase == .failed {
                LiveVoiceCallButton(symbol: "arrow.clockwise", title: AppLocalization.string("Try again"), action: onRetry)
                // A mode that keeps refusing (a plan's limit, a provider's
                // outage) needn't end the conversation (#964).
                if let modeSwitch {
                    LiveVoiceCallModeMenuButton(modeSwitch: modeSwitch)
                }
            } else {
                LiveVoiceCallButton(
                    symbol: isMicrophoneMuted ? "mic.slash.fill" : "mic.fill",
                    title: isMicrophoneMuted ? AppLocalization.string("Unmute") : AppLocalization.string("Mute"),
                    style: isMicrophoneMuted ? .selected : .normal,
                    voiceOverLabel: isMicrophoneMuted ? AppLocalization.string("Unmute microphone") : AppLocalization.string("Mute microphone"),
                    action: onToggleMute
                )
                .disabled(!canMute)
                if callSpeaker.isShown {
                    NativeCallSpeakerButton(speaker: callSpeaker)
                }
                LiveVoiceCallButton(
                    symbol: isSpeakerMuted ? LiveVoiceCallButton.silencedSymbol : LiveVoiceCallButton.silenceSymbol,
                    title: isSpeakerMuted ? AppLocalization.string("Sound on", table: .voice) : AppLocalization.string("Silence", table: .voice),
                    style: isSpeakerMuted ? .selected : .normal,
                    voiceOverLabel: isSpeakerMuted
                        ? AppLocalization.string("Turn the assistant's sound back on", table: .voice)
                        : AppLocalization.string("Silence the assistant", table: .voice),
                    action: onToggleSpeaker
                )
                .disabled(!canMute)
                // On an open speaker the mic is closed while the assistant
                // talks, so this is the way to cut in.
                if let onInterrupt {
                    LiveVoiceCallButton(
                        // Not a hand: that is asking first's (#451).
                        symbol: "stop.fill",
                        title: AppLocalization.string("Interrupt"),
                        voiceOverHint: canInterrupt
                            ? AppLocalization.string("Stops the assistant so you can speak", table: .voice)
                            : AppLocalization.string("Available while the assistant is speaking", table: .voice),
                        action: onInterrupt
                    )
                    .disabled(!canInterrupt)
                }
                if showsPhoto {
                    LiveVoiceCallPhotoButton(appState: appState)
                        .disabled(!canMute)
                }
                if let liveVideo, showsLiveVideo {
                    LiveVoiceCallLiveVideoButton(controller: liveVideo, enabled: canMute)
                }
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
                action: onEnd
            )
        }
        .frame(maxWidth: .infinity)
        .modifier(LiveVoiceCallButtonRowFit(slots: controlSlots))
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    /// How many buttons `controls` shows.
    private var controlSlots: Int {
        let shared = 2 // Transcript, End
        if phase == .failed { return shared + 1 + (modeSwitch == nil ? 0 : 1) }
        return shared + 2 + (onInterrupt == nil ? 0 : 1) + (callSpeaker.isShown ? 1 : 0) + (showsPhoto ? 1 : 0) + (showsLiveVideo ? 1 : 0)
    }

    /// The Camera, on a device that has one.
    private var showsPhoto: Bool {
        showsCamera && CameraCapture.isAvailable
    }

    private var showsLiveVideo: Bool {
        liveVideo != nil && LocalLiveVideoController.isSupportedOnDevice
    }
}

private struct LiveVoiceCallLiveVideoButton: View {
    @ObservedObject var controller: LocalLiveVideoController
    let enabled: Bool

    var body: some View {
        LiveVoiceCallButton(
            symbol: controller.isStreaming ? "video.fill" : "video",
            title: AppLocalization.string("Live video", table: .voice),
            style: controller.isStreaming ? .selected : .normal,
            voiceOverLabel: controller.isStreaming
                ? AppLocalization.string("Stop live video", table: .voice)
                : AppLocalization.string("Start live video", table: .voice),
            voiceOverHint: AppLocalization.string("Shares 1 frame per second from your camera during this Local Live call", table: .voice),
            action: { controller.toggle() }
        )
        .disabled(!enabled)
        .accessibilityAddTraits(controller.isStreaming ? .isSelected : [])
        .accessibilityIdentifier("voice.localLive.liveVideoButton")
    }
}

/// Who pays for a GPT-Live call. The API key and Nous credits stand out in attention
/// amber: they are billed by call time, unlike the ChatGPT plan.
struct LiveVoiceBillingBadge: View {
    let billing: GPTLiveBilling

    var body: some View {
        let tint: Color = billing.isMetered ? .conduitAttention : .secondary
        Label {
            Text(verbatim: billing.badge)
        } icon: {
            Image(systemName: billing.isMetered ? "creditcard" : "person.crop.circle")
        }
        .scaledFont(.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.15)))
        .lineLimit(1)
    }
}

/// "Working in <chat>" under the title while the call is attached to one.
/// Tapping it opens that chat.
private struct LiveVoiceCallThreadLabel: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let onOpenChat: (ConduitAppLink) -> Void

    var body: some View {
        if let thread = jobs.liveThread {
            CallChatTitleLink(link: thread.appLink, onOpenChat: onOpenChat) {
                Text(verbatim: thread.title)
                    .scaledFont(.footnote)
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// The attached chat's name in a call's header, as a link to that chat
/// (#698): a small chevron says it opens. Plain text when there is no
/// chat to open.
private struct CallChatTitleLink<Title: View>: View {
    let link: ConduitAppLink?
    let onOpenChat: ((ConduitAppLink) -> Void)?
    @ViewBuilder let label: () -> Title
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let link, let onOpenChat {
            Button {
                onOpenChat(link)
            } label: {
                HStack(spacing: 3) {
                    label()
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .multilineTextAlignment(.center)
                    Image(systemName: "chevron.forward")
                        .scaledFont(.caption2.weight(.semibold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                // The whole title column takes the tap, not just the name:
                // a short name was a small target beside the chevron (#698).
                .frame(maxWidth: .infinity)
                // A 44 pt tap target without moving the header: the padding
                // widens the hit area and the negative padding takes the
                // space back.
                .padding(.vertical, 14)
                .contentShape(Rectangle())
                .padding(.vertical, -14)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isLink)
            // The header reads as one element; this keeps the link reachable.
            .accessibilityAction(named: Text(verbatim: AppLocalization.string("Open chat"))) { onOpenChat(link) }
        } else {
            label()
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .multilineTextAlignment(.center)
        }
    }
}

/// Inline transient banner under the call header for the Ask First toggle,
/// reserving its own vertical space so it never covers route pills or captions.
private struct LiveVoiceAskFirstBanner: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            Text(verbatim: text)
                .scaledFont(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .conduitGlassControl(cornerRadius: 16, interactive: false)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Asking first for this call (#451). It shows the call's own setting, so a
/// switch the user asked for by voice shows here too. A raised hand reads
/// as "hold it for my OK"; a short caption says what it means whenever it
/// switches, and the first time it shows.
private struct LiveVoiceAskFirstButton: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    @Binding var caption: String?
    @AppStorage("conduit.liveVoiceAskFirstHintShown") private var hintShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var captionTask: Task<Void, Never>?

    var body: some View {
        let isOn = jobs.asksBeforeSending
        Button {
            jobs.setAsksBeforeSending(!isOn)
        } label: {
            Image(systemName: isOn ? "hand.raised.fill" : "hand.raised.slash")
                .scaledFont(.body.weight(.semibold))
                .conduitFixedGlyph()
                .foregroundStyle(isOn ? Color.conduitAccent : Color.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .conduitGlassControl(cornerRadius: 22, tint: isOn ? .conduitAccent.opacity(0.14) : .clear)
        .accessibilityShowsLargeContentViewer {
            Label {
                Text("Ask before sending to Hermes")
            } icon: {
                Image(systemName: isOn ? "hand.raised.fill" : "hand.raised.slash")
            }
        }
        .accessibilityLabel(Text("Ask before sending to Hermes"))
        .accessibilityValue(isOn ? Text("On") : Text("Off"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onChange(of: isOn) { _, on in
            // Switched it: they've seen what it means.
            hintShown = true
            showCaption(for: on)
        }
        .onAppear {
            guard !hintShown else { return }
            showCaption(for: isOn)
        }
        .onDisappear {
            captionTask?.cancel()
            caption = nil
        }
    }

    private func showCaption(for on: Bool) {
        captionTask?.cancel()
        let text = on
            ? AppLocalization.string("Asking before sending to Hermes", table: .voice)
            : AppLocalization.string("Sending straight to Hermes", table: .voice)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { caption = text }
        // The caption itself is hidden from VoiceOver: said once instead.
        AccessibilityNotification.Announcement(text).post()
        captionTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            // The first-time hint counts once it was on screen in full.
            hintShown = true
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.3)) { caption = nil }
        }
    }
}

/// One of the call screen's round controls, the icon over its name. Classic
/// voice's V2 screen uses the same row.
struct LiveVoiceCallButton: View {
    enum Style {
        case normal
        case selected
        case destructive
    }

    /// Silence's glyph (#487): the assistant's voice, not a speaker, so it
    /// isn't taken for the Speaker button beside it in a call from Hermes.
    static let silenceSymbol = "waveform"
    static let silencedSymbol = "waveform.slash"

    let symbol: String
    let title: String
    var style: Style = .normal
    var voiceOverLabel: String?
    var voiceOverHint: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LiveVoiceCallButtonFace(symbol: symbol, title: title, style: style)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: voiceOverLabel ?? title))
        .accessibilityHint(Text(verbatim: voiceOverHint ?? ""))
    }
}

/// A call button's round glyph and caption, for a button or a menu.
struct LiveVoiceCallButtonFace<Icon: View>: View {
    let symbol: String
    let title: String
    /// The round glyph, or a control around it.
    let icon: Icon
    /// True when `icon` is its own control, named for VoiceOver: the
    /// caption is then only for the eye.
    var iconIsControl = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    private var captionColor: Color {
        if isEnabled {
            return Color.primary.opacity(contrast == .increased ? 0.92 : 0.80)
        }
        return Color.primary.opacity(contrast == .increased ? 0.68 : 0.56)
    }

    var body: some View {
        VStack(spacing: 6) {
            icon
            Text(verbatim: title)
                .scaledFont(.caption)
                .foregroundStyle(captionColor)
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.75)
                // A fifth of the width can't hold larger titles without
                // hyphenating; touch and hold shows the name large.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityHidden(iconIsControl)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityShowsLargeContentViewer {
            Label { Text(verbatim: title) } icon: { Image(systemName: symbol) }
        }
    }
}

extension LiveVoiceCallButtonFace where Icon == LiveVoiceCallButtonIcon {
    init(symbol: String, title: String, style: LiveVoiceCallButton.Style = .normal) {
        self.init(symbol: symbol, title: title, icon: LiveVoiceCallButtonIcon(symbol: symbol, style: style))
    }
}

/// A call button that opens the voice mode menu. Only the round glyph is the
/// menu's label: on iOS 26 a menu draws its label's glass over the whole
/// label, so with the caption inside, the button became a large rounded
/// slab that clipped its caption.
struct LiveVoiceCallModeMenuButton: View {
    let modeSwitch: VoiceModeSwitch

    private static let symbol = "arrow.triangle.swap"

    var body: some View {
        let title = AppLocalization.string("Switch voice", table: .voice)
        LiveVoiceCallButtonFace(
            symbol: Self.symbol,
            title: title,
            icon: VoiceModeMenu(modeSwitch: modeSwitch) {
                LiveVoiceCallButtonIcon(symbol: Self.symbol)
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(verbatim: title)),
            iconIsControl: true
        )
    }
}

/// A call button's round glyph.
struct LiveVoiceCallButtonIcon: View {
    let symbol: String
    var style: LiveVoiceCallButton.Style = .normal

    @ScaledMetric(relativeTo: .title3) private var scaledDiameter: CGFloat = 62
    @Environment(\.liveVoiceCallButtonSlotWidth) private var slotWidth
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    /// Capped so five buttons still fit across a phone at the largest
    /// text sizes, and narrower when a row holds six or seven (Camera, and
    /// Speaker in a call from Hermes).
    private var diameter: CGFloat {
        let fits = slotWidth.map { max(44, $0 - 6) } ?? .infinity
        return min(scaledDiameter, 66, fits)
    }

    var body: some View {
        let glyph = Image(systemName: symbol)
            .scaledFont(.title3.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(width: diameter, height: diameter)
        switch style {
        case .normal:
            glyph
                .foregroundStyle(
                    isEnabled
                        ? Color.primary
                        : Color.primary.opacity(contrast == .increased ? 0.68 : 0.55)
                )
                .conduitGlassControl(cornerRadius: diameter / 2, interactive: isEnabled)
        case .selected:
            glyph
                .foregroundStyle(Color(.systemBackground))
                .background(Circle().fill(Color.primary))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                .opacity(isEnabled ? 1 : 0.65)
        case .destructive:
            glyph
                .foregroundStyle(.white)
                .background(Circle().fill(Color.red))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                .opacity(isEnabled ? 1 : 0.65)
        }
    }
}

struct LiveVoiceTranscriptBubble: View {
    let entry: VoiceConversationTranscriptEntry
    let label: String

    private var isUser: Bool { entry.speaker == .user }

    var body: some View {
        Text(entry.text)
            .scaledFont(.body)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                (isUser ? Color.conduitAccent : Color.conduitAura).opacity(0.16),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .frame(maxWidth: 320, alignment: isUser ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
    }
}

/// The call's orb. Where Metal is available it is the liquid glass orb (see
/// LiquidOrbView): calm and grey-gold at rest, a slow cool blue while the
/// call listens, fast bright gold swelling as the assistant speaks; the small
/// accessory orb is a still frame of the same look. Otherwise, and for a
/// failed call, it is a soft sphere drawn from gradients that breathes and
/// pulses the same way. Phase decides colour and motion; there is no audio
/// level feed common to every engine.
struct LiveVoiceOrb: View {
    let phase: LiveVoiceCallPhase
    /// Off for a small accessory orb: it keeps its colour but stays still.
    var animates = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LiveVoiceOrbPower.preferenceKey) private var motionEnabled = true
    @ObservedObject private var power = DevicePowerState.shared

    /// Whether this orb moves: also off when the user turned the motion
    /// off or the phone runs hot (see LiveVoiceOrbPower).
    private var isMoving: Bool {
        LiveVoiceOrbPower.animates(
            requested: animates,
            enabled: motionEnabled,
            reduceMotion: reduceMotion,
            thermalState: power.thermalState
        )
    }

    struct Motion: Equatable {
        /// Scale swing either side of 1.
        var amplitude: Double
        /// Radians per second of the main swing.
        var speed: Double
        var opacity: Double
    }

    static func motion(for phase: LiveVoiceCallPhase) -> Motion {
        switch phase {
        case .connecting: return Motion(amplitude: 0.05, speed: 1.4, opacity: 0.65)
        case .listening: return Motion(amplitude: 0.035, speed: 1.9, opacity: 1)
        case .speaking: return Motion(amplitude: 0.06, speed: 4.6, opacity: 1)
        case .idle, .muted: return Motion(amplitude: 0, speed: 0, opacity: 0.8)
        case .ending: return Motion(amplitude: 0.02, speed: 1, opacity: 0.6)
        case .failed: return Motion(amplitude: 0, speed: 0, opacity: 0.9)
        }
    }

    struct LiquidLook: Equatable {
        var state: LiquidOrbState
        /// How strongly it swells as if speaking, 0...1.
        var speech: Float
    }

    static func liquidLook(for phase: LiveVoiceCallPhase) -> LiquidLook {
        switch phase {
        case .connecting, .listening: return LiquidLook(state: .listening, speech: 0)
        case .speaking: return LiquidLook(state: .speaking, speech: 1)
        case .idle, .muted, .ending, .failed: return LiquidLook(state: .idle, speech: 0)
        }
    }

    private var tint: Color {
        switch phase {
        case .connecting, .listening: return .conduitAura
        case .speaking: return .conduitAccent
        case .idle, .muted, .ending: return Color(.systemGray)
        case .failed: return .red
        }
    }

    var body: some View {
        // A failed call keeps the red gradient orb, the clearest failure signal.
        if phase != .failed, let pipeline = LiquidOrbPipeline.shared {
            liquidOrb(pipeline)
        } else {
            gradientOrb
        }
    }

    private func liquidOrb(_ pipeline: LiquidOrbPipeline) -> some View {
        let look = Self.liquidLook(for: phase)
        return GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            // The sphere fills 72% of its canvas and the glow the rest: draw
            // it larger than the frame so the sphere itself keeps the old
            // orb's size, without the glow taking layout space.
            LiquidOrbView(
                pipeline: pipeline,
                state: look.state,
                speech: look.speech,
                animates: isMoving,
                framesPerSecond: LiveVoiceOrbPower.framesPerSecond(speaking: look.state == .speaking, lowPowerMode: power.isLowPowerModeEnabled)
            )
                .frame(width: size * 1.3, height: size * 1.3)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .opacity(Self.motion(for: phase).opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: phase)
    }

    @ViewBuilder
    private var gradientOrb: some View {
        let motion = Self.motion(for: phase)
        let moves = isMoving && motion.amplitude > 0
        // 30 fps is plenty for a slow swell and spares ProMotion's 120 Hz.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moves)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            // Two sines a little out of step read as breathing, not a metronome.
            let swing = moves
                ? motion.amplitude * (0.7 * sin(t * motion.speed) + 0.3 * sin(t * motion.speed * 1.7 + 1))
                : 0
            GeometryReader { proxy in
                let size = min(proxy.size.width, proxy.size.height)
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.45))
                        .blur(radius: size * 0.18)
                        .scaleEffect(1.02 + swing * 2.2)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(0.85), tint, tint.opacity(0.75), Color.black.opacity(0.55)],
                                center: UnitPoint(x: 0.34, y: 0.28),
                                startRadius: 0,
                                endRadius: size * 0.78
                            )
                        )
                        .overlay {
                            // A slow sheen keeps a resting orb from looking flat.
                            Circle()
                                .fill(
                                    AngularGradient(
                                        colors: [.clear, Color.white.opacity(0.28), .clear, tint.opacity(0.4), .clear],
                                        center: .center,
                                        angle: .radians(moves ? t * 0.6 : 0)
                                    )
                                )
                                .blendMode(.plusLighter)
                                .blur(radius: size * 0.04)
                        }
                        .clipShape(Circle())
                        .scaleEffect(1 + swing)
                }
                .frame(width: size, height: size)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(motion.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: phase)
    }
}

/// V2's call header: the chat the call works in (or "Voice call"), and
/// under it the profile, the engine and how long the call has run.
struct V2CallHeaderTitle: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let engine: String
    let profile: String
    /// Opens the attached chat when its name is tapped; nil leaves it text.
    var onOpenChat: ((ConduitAppLink) -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 2) {
            CallChatTitleLink(link: jobs.liveThread?.appLink, onOpenChat: onOpenChat) {
                Text(verbatim: jobs.liveThread?.title ?? AppLocalization.string("Voice call"))
                    .scaledFont(.headline)
            }
            // The subtitle is hidden below; VoiceOver still hears the
            // profile and engine, just not the ticking clock.
            .accessibilityValue(Text(verbatim: [profile, engine].filter { !$0.isEmpty }.joined(separator: ", ")))
            // Ticks once a second while the call runs; nothing redraws
            // before it starts or after it ends.
            TimelineView(ConduitTickSchedule(interval: 1, paused: jobs.liveCallStartedAt == nil)) { context in
                Text(verbatim: subtitle(at: context.date))
                    .scaledFont(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The header reads as one element: a label changing every second
            // would keep VoiceOver from settling on it. The state is announced.
            .accessibilityHidden(true)
            // The chat link's tap area reaches under this line.
            .allowsHitTesting(false)
        }
    }

    private func subtitle(at now: Date) -> String {
        var parts = [profile, engine]
        if let started = jobs.liveCallStartedAt {
            parts.append(Self.clock(max(0, now.timeIntervalSince(started))))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 0:12, 4:05, 1:02:09.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// V2's call captions: the line before at 19 pt, faded; the line being
/// said at 28 pt. `pending` is speech still being recognised, drawn after
/// them at 38%.
struct V2CallCaptions: View {
    let lines: [VoiceConversationTranscriptEntry]
    var pending: String? = nil
    /// The VoiceOver label for a line.
    let label: (VoiceConversationTranscriptEntry) -> String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title) private var currentLineSize: CGFloat = 28
    @ScaledMetric(relativeTo: .title3) private var previousLineSize: CGFloat = 19

    var body: some View {
        // With words still arriving, the last said line is the previous one.
        let shown = pending == nil ? lines : Array(lines.suffix(1))
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                let isLatest = pending == nil && index == shown.count - 1
                Text(verbatim: entry.text)
                    .font(isLatest ? .system(size: currentLineSize, weight: .semibold) : .system(size: previousLineSize))
                    .foregroundStyle(Color.primary.opacity(isLatest ? 1 : 0.42))
                    .lineLimit(isLatest ? 5 : 2)
                    .truncationMode(.head)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(label(entry))
            }
            if let pending {
                Text(verbatim: pending)
                    .font(.system(size: currentLineSize, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.38))
                    .lineLimit(5)
                    .truncationMode(.head)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(Text(verbatim: AppLocalization.string("You: \(pending)")))
                    .accessibilityHint(Text("Still listening"))
            }
        }
        .frame(maxWidth: .infinity, minHeight: dynamicTypeSize.isAccessibilitySize ? 72 : 120, alignment: .bottomLeading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: shown.map(\.id))
    }
}

/// V2's call level: thirty thin bars over a soft glow, coloured by state
/// (blue listening, gold speaking, grey muted, red failed). No engine feeds
/// a common audio level, so the bars move with the phase, like the orb did.
/// They hold still under Reduce Motion, with the orb's motion setting off,
/// and when the phone runs hot.
struct V2CallLevelBars: View {
    let phase: LiveVoiceCallPhase
    /// Five for the minimised bar's small version.
    var barCount = 30
    var glows = true
    /// The microphone's level, 0...1, where the engine has one (classic
    /// voice): while listening the bars rise with the user's voice.
    var inputFraction: Double? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LiveVoiceOrbPower.preferenceKey) private var motionEnabled = true
    @ObservedObject private var power = DevicePowerState.shared

    private var tint: Color {
        switch phase {
        case .connecting, .listening: return .conduitAura
        case .speaking: return .conduitAccent
        case .idle, .muted, .ending: return Color(.systemGray)
        case .failed: return .red
        }
    }

    private var moves: Bool {
        let motion = LiveVoiceOrb.motion(for: phase)
        return motion.amplitude > 0 && LiveVoiceOrbPower.animates(
            requested: true,
            enabled: motionEnabled,
            reduceMotion: reduceMotion,
            thermalState: power.thermalState
        )
    }

    var body: some View {
        let motion = LiveVoiceOrb.motion(for: phase)
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !moves)) { context in
            let t = moves ? context.date.timeIntervalSinceReferenceDate : 0
            GeometryReader { proxy in
                let breath = moves ? 0.5 + 0.5 * sin(t * 1.3) : 0.5
                ZStack {
                    if glows {
                        Ellipse()
                            .fill(tint.opacity(0.18 + 0.14 * breath))
                            .blur(radius: 28)
                            .frame(width: proxy.size.width * 0.9, height: proxy.size.height * 0.8)
                    }
                    HStack(alignment: .center, spacing: barCount > 10 ? 3 : 2) {
                        ForEach(0..<barCount, id: \.self) { index in
                            Capsule()
                                .fill(tint)
                                .frame(height: proxy.size.height * level(index, time: t, motion: motion))
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .opacity(motion.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: phase)
    }

    /// A bar's height, 0...1: an arch across the row (taller in the
    /// middle) that ripples faster and higher while the assistant speaks.
    private func level(_ index: Int, time: TimeInterval, motion: LiveVoiceOrb.Motion) -> CGFloat {
        let position = Double(index) / Double(max(1, barCount - 1))
        let arch = 0.25 + 0.5 * sin(position * .pi)
        guard moves else { return CGFloat(phase == .muted || phase == .idle ? 0.08 : arch * 0.6) }
        let swing = motion.amplitude * 8
        if phase == .listening, let inputFraction {
            // Low and gently rippling in silence, up to the full arch at speech.
            let ripple = 0.5 + 0.5 * sin(time * motion.speed * 2 + position * 9)
            let lift = 0.2 + 0.8 * inputFraction
            return CGFloat(max(0.06, min(1, arch * lift * (0.75 + 0.25 * ripple))))
        }
        let ripple = 0.6 * sin(time * motion.speed * 2 + position * 9) + 0.4 * sin(time * motion.speed * 3.1 + position * 23)
        return CGFloat(max(0.06, min(1, arch + ripple * swing * arch)))
    }
}

/// The call screen's Speaker button, during a call from Hermes on an
/// iPhone: Conduit's screen covers CallKit's, whose own Speaker button iOS
/// only shows on the lock screen or away from the app. Lit while the call
/// plays from the loudspeaker, whichever control put it there; off goes
/// back to the earpiece, or the headset that is on.
struct NativeCallSpeakerButton: View {
    @ObservedObject var speaker: NativeCallSpeakerState

    var body: some View {
        LiveVoiceCallButton(
            symbol: "speaker.wave.3.fill",
            title: AppLocalization.string("Speaker"),
            style: speaker.isOn ? .selected : .normal,
            voiceOverHint: AppLocalization.string("Plays the call on the loudspeaker"),
            action: { _ = VoiceAudioSessionCoordinator.shared.setNativeCallSpeaker(!speaker.isOn) }
        )
        .accessibilityValue(speaker.isOn ? Text("On") : Text("Off"))
        .accessibilityAddTraits(speaker.isOn ? .isSelected : [])
    }
}

private struct LiveVoiceCallButtonSlotWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// The width each button of a call's control row has, so a row of seven
    /// shrinks its circles to fit instead of running off the screen.
    var liveVoiceCallButtonSlotWidth: CGFloat? {
        get { self[LiveVoiceCallButtonSlotWidthKey.self] }
        set { self[LiveVoiceCallButtonSlotWidthKey.self] = newValue }
    }
}

/// Measures a call's control row and hands each button its share.
struct LiveVoiceCallButtonRowFit: ViewModifier {
    let slots: Int
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .environment(\.liveVoiceCallButtonSlotWidth, width > 0 && slots > 0 ? width / CGFloat(slots) : nil)
    }
}
