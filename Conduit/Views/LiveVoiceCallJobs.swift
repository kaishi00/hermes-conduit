//
//  LiveVoiceCallJobs.swift
//  Conduit
//
//  The jobs a live call starts and what its voice model puts on screen, on
//  the call screen: the latest one above the captions, each one in the
//  transcript where it started, and its full content in a sheet over the
//  call. The voice model only reads a summary aloud; the content is already
//  on the phone, so nothing is written to the host mid-call.
//

import SwiftUI

/// One job's card: what it is, how it is going, and a tap to read it.
struct LiveVoiceJobCard: View {
    let job: VoiceBackgroundJob
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                statusIcon
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: job.title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(verbatim: Self.statusText(for: job))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.conduitTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .conduitGlassControl(cornerRadius: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(job.title), \(Self.statusText(for: job))"))
        .accessibilityHint(Text("Shows the full result"))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch job.status {
        case .starting, .running:
            ProgressView()
                .controlSize(.small)
        case .needsInput:
            Image(systemName: "questionmark.bubble.fill")
                .foregroundStyle(Color.conduitAttention)
        case .finished:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.conduitAccent)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "xmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    static func statusText(for job: VoiceBackgroundJob) -> String {
        switch job.status {
        case .starting, .running:
            // Hermes calls once it's done, after the call (#449).
            guard job.callsBackWhenDone else { return AppLocalization.string("Working…") }
            return AppLocalization.string("Working…") + " · " + HermesCallCopy.jobCardNote
        case .needsInput: return AppLocalization.string("Waiting for you")
        case .finished:
            return hasResult(job) ? AppLocalization.string("Ready") : AppLocalization.string("Done")
        case .failed: return AppLocalization.string("Failed")
        case .cancelled: return AppLocalization.string("Cancelled")
        }
    }

    static func hasResult(_ job: VoiceBackgroundJob) -> Bool {
        !(job.result ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// The newest job or screen card of the call, above the captions, with how
/// many more there are. Observes the jobs itself so their progress doesn't
/// redraw the whole call.
struct LiveVoiceCallJobStrip: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let onSelectJob: (UUID) -> Void
    let onSelectScreen: (VoiceScreenCard) -> Void

    var body: some View {
        let callJobs = jobs.callJobs(jobs.liveCallID)
        let cards = jobs.callScreenCards(jobs.liveCallID)
        let count = callJobs.count + cards.count
        if count > 0 {
            VStack(spacing: 6) {
                if let card = cards.last, card.shownAt >= (callJobs.last?.startedAt ?? .distantPast) {
                    LiveVoiceScreenCardRow(card: card) { onSelectScreen(card) }
                } else if let latest = callJobs.last {
                    LiveVoiceJobCard(job: latest) { onSelectJob(latest.id) }
                }
                if count > 1 {
                    Text("\(count - 1) more in the transcript")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// A card the voice model put on screen, as a row to open it again.
struct LiveVoiceScreenCardRow: View {
    let card: VoiceScreenCard
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundStyle(Color.conduitAccent)
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: Self.title(for: card))
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !card.title.isEmpty {
                        Text("On screen")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.conduitTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .conduitGlassControl(cornerRadius: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: card.title.isEmpty
            ? AppLocalization.string("On screen")
            : "\(card.title), \(AppLocalization.string("On screen"))"))
        .accessibilityHint(Text("Shows it again"))
        .accessibilityAddTraits(.isButton)
    }

    static func title(for card: VoiceScreenCard) -> String {
        card.title.isEmpty ? AppLocalization.string("On screen") : card.title
    }
}

/// One row of a live call's transcript panel.
enum LiveVoiceCallItem: Identifiable, Equatable {
    case line(VoiceConversationTranscriptEntry)
    case job(VoiceBackgroundJob)
    case screen(VoiceScreenCard)

    var id: UUID {
        switch self {
        case .line(let entry): return entry.id
        case .job(let job): return job.id
        case .screen(let card): return card.id
        }
    }
}

/// The call's transcript with each job and screen card placed where it
/// started.
struct LiveVoiceCallTimeline<Line: View>: View {
    let transcript: [VoiceConversationTranscriptEntry]
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let line: (VoiceConversationTranscriptEntry) -> Line
    let onSelectJob: (UUID) -> Void
    let onSelectScreen: (VoiceScreenCard) -> Void

    typealias Item = LiveVoiceCallItem

    var body: some View {
        let items = Self.items(
            transcript: transcript,
            jobs: jobs.callJobs(jobs.liveCallID),
            screens: jobs.callScreenCards(jobs.liveCallID)
        )
        ForEach(items) { item in
            switch item {
            case .line(let entry):
                line(entry)
            case .job(let job):
                LiveVoiceJobCard(job: job) { onSelectJob(job.id) }
                    .frame(maxWidth: 320, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .screen(let card):
                LiveVoiceScreenCardRow(card: card) { onSelectScreen(card) }
                    .frame(maxWidth: 320, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Lines in order, each job or card after the line it started after
    /// (by id, else by count), earlier ones first; one anchored past the
    /// end goes last.
    static func items(
        transcript: [VoiceConversationTranscriptEntry],
        jobs: [VoiceBackgroundJob],
        screens: [VoiceScreenCard] = []
    ) -> [Item] {
        // Most calls start no job and show no card: just the lines, with no
        // index to build (issue 1960).
        if jobs.isEmpty, screens.isEmpty { return transcript.map(Item.line) }
        var positions: [UUID: Int] = [:]
        for (index, entry) in transcript.enumerated() where positions[entry.id] == nil {
            positions[entry.id] = index
        }
        func position(of anchor: VoiceJobCallAnchor?) -> Int {
            if let after = anchor?.afterEntryID, let index = positions[after] {
                return index + 1
            }
            return anchor?.transcriptIndex ?? 0
        }
        var placed: [LiveVoiceTimelinePlacement] = []
        for job in jobs {
            placed.append(LiveVoiceTimelinePlacement(
                order: placed.count, item: .job(job), position: position(of: job.callAnchor), time: job.startedAt
            ))
        }
        for card in screens {
            placed.append(LiveVoiceTimelinePlacement(
                order: placed.count, item: .screen(card), position: position(of: card.callAnchor), time: card.shownAt
            ))
        }
        placed.sort(by: LiveVoiceTimelinePlacement.precedes)
        var items: [Item] = []
        var next = 0
        for (index, entry) in transcript.enumerated() {
            while next < placed.count, placed[next].position <= index {
                items.append(placed[next].item)
                next += 1
            }
            items.append(.line(entry))
        }
        for remaining in placed[next...] {
            items.append(remaining.item)
        }
        return items
    }
}

/// A job or card and the transcript position it goes before.
private struct LiveVoiceTimelinePlacement {
    let order: Int
    let item: LiveVoiceCallItem
    let position: Int
    let time: Date

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.position != rhs.position { return lhs.position < rhs.position }
        if lhs.time != rhs.time { return lhs.time < rhs.time }
        return lhs.order < rhs.order
    }
}

/// What the voice model put on screen, over the call.
struct LiveVoiceScreenCardSheet: View {
    let title: String
    let markdown: String
    let cards: [RichCard]

    init(card: VoiceScreenCard) {
        self.init(title: LiveVoiceScreenCardRow.title(for: card), markdown: card.markdown, cards: card.cards)
    }

    /// A card Hermes showed in a Classic voice conversation, which has no
    /// call screen to keep it on.
    init(title: String, markdown: String, cards: [RichCard] = []) {
        self.title = title.isEmpty ? AppLocalization.string("On screen") : title
        self.markdown = markdown
        self.cards = cards
    }

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The card's pictures, which a tapped one pages through.
    @State private var imageGallery = ImageGallerySource()

    var body: some View {
        NavigationStack {
            ScrollView {
                let callMediaResolver = appState.gatewayMediaResolver(
                    forDashboard: appState.voiceCallDashboardID,
                    profile: appState.voiceCallProfile
                )
                VStack(alignment: .leading, spacing: 16) {
                    if !cards.isEmpty {
                        // A call going on on another dashboard reads its
                        // diffs, rounds and local card media on that dashboard's Hermes.
                        RichCardsView(cards: cards)
                            .environment(\.richCardHostDashboard, appState.voiceCallDashboardID)
                            .environment(\.gatewayMediaFiles, callMediaResolver)
                    }
                    if !markdown.isEmpty {
                        // Hermes' own images (MEDIA: paths) load through the call dashboard's gateway.
                        let _ = imageGallery.update { [markdown] in
                            ChatImageGallery.markdownItems(markdown, resolver: callMediaResolver, recognizesGatewayMedia: true)
                        }
                        MarkdownText(source: markdown, gatewayMediaDataURL: { path in
                            await callMediaResolver.dataURL(for: path)
                        })
                        .environment(\.gatewayMediaFiles, callMediaResolver)
                        .environment(\.imageGallery, imageGallery)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// A job's full result over the call. Follows the job, so it fills in when
/// the job finishes while open.
struct LiveVoiceJobResultSheet: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let jobID: UUID
    let onOpenChat: (String) -> Void

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The job as last seen, so a job the ledger prunes while open (it only
    /// keeps the latest settled ones) stays readable.
    @State private var lastSeen: VoiceBackgroundJob?
    /// The result's pictures, which a tapped one pages through.
    @State private var imageGallery = ImageGallerySource()

    private var job: VoiceBackgroundJob? { jobs.jobs.first { $0.id == jobID } ?? lastSeen }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let job {
                        content(for: job)
                    } else {
                        Text("The full result is in its chat.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(job?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { lastSeen = job }
            .onChange(of: jobs.jobs.first { $0.id == jobID }) { _, current in
                if let current { lastSeen = current }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // A job on another profile opens from that profile; the
                // link only reaches chats on the one in use.
                if let job, job.profile == nil || job.profile == appState.activeProfile,
                   let id = Self.chatID(job) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Open chat") { onOpenChat(id) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func content(for job: VoiceBackgroundJob) -> some View {
        Label {
            Text(verbatim: LiveVoiceJobCard.statusText(for: job))
        } icon: {
            if job.status.isActive { ProgressView().controlSize(.small) }
        }
        .scaledFont(.subheadline)
        .foregroundStyle(.secondary)
        if let result = job.result, LiveVoiceJobCard.hasResult(job) {
            // Hermes' own images (MEDIA: paths) load through the gateway,
            // from the profile the job ran in.
            let profile = job.profile ?? appState.activeProfile
            let resolver = appState.gatewayMediaResolver(for: profile)
            let _ = imageGallery.update {
                ChatImageGallery.markdownItems(result, resolver: resolver, recognizesGatewayMedia: true)
            }
            MarkdownText(source: result, gatewayMediaDataURL: { path in
                await appState.gatewayMediaDataURL(for: path, profile: profile)
            })
            .environment(\.gatewayMediaFiles, resolver)
            .environment(\.imageGallery, imageGallery)
        } else if job.status.isActive {
            Text("Hermes is still working on this. The result will show here.")
                .foregroundStyle(.secondary)
        } else if case .failed(let reason) = job.status {
            Text(verbatim: reason)
                .foregroundStyle(.secondary)
        } else if job.status == .cancelled {
            Text("This job was cancelled.")
                .foregroundStyle(.secondary)
        } else {
            Text("The full result is in its chat.")
                .foregroundStyle(.secondary)
        }
    }

    static func chatID(_ job: VoiceBackgroundJob) -> String? {
        [job.storedSessionID, job.runtimeSessionID].compactMap { $0 }.first { !$0.isEmpty }
    }
}

/// What Hermes waits on the user for during a live call, with the chat's
/// buttons: an approval, question or input request in the call's own chat
/// (its cards, as Classic voice shows them), else one a job of the call
/// waits on. A spoken answer works too, except for an input request. Observes the app only here, so the rest of the call
/// doesn't redraw with it.
struct LiveVoiceWaitingPanel: View {
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    /// When true (the V2 call stage at large text sizes), a tall waiting card
    /// scrolls inside its own bounded viewport instead of pushing choices or
    /// the Send button off screen while captions and level bars stay visible.
    var scrollsWhenTall = false
    @EnvironmentObject private var appState: AppState
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        let chatCards = appState.openChatWaitingCards
        if !chatCards.isEmpty {
            wrap(VoiceApprovalPanel(approvals: chatCards))
        } else if let job = jobs.callJobs(jobs.liveCallID).first(where: Self.waits) {
            wrap(LiveVoiceJobWaitingCard(job: job, jobs: jobs))
        }
    }

    /// Fallback ceiling before the first geometry pass measures the waiting
    /// card, so the `ScrollView` never expands greedily on frame 1 at AX sizes.
    static let initialScrollMaxHeight: CGFloat = 240

    @ViewBuilder
    private func wrap<Content: View>(_ card: Content) -> some View {
        if scrollsWhenTall {
            ScrollView {
                card
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            contentHeight = height
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: contentHeight > 0 ? contentHeight : Self.initialScrollMaxHeight)
        } else {
            card
        }
    }

    static func waits(_ job: VoiceBackgroundJob) -> Bool {
        // One the call let go of (its chat deleted, issue 1797) isn't the call's to answer.
        guard job.status == .needsInput, !job.isDetachedThreadTurn else { return false }
        return job.waitingApproval != nil || job.waitingQuestion.flatMap { HermesCallWaiting(clarify: $0)?.openQuestion } != nil
    }
}

/// A job's approval or question on the call screen: Run and Reject, or the
/// question's choices, answered as the job's chat card would answer them.
struct LiveVoiceJobWaitingCard: View {
    let job: VoiceBackgroundJob
    let jobs: VoiceBackgroundJobSupervisor
    @State private var sending = false
    /// A multi-select question's picks, sent together as the chat's card does.
    @State private var picked: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: job.title)
                .scaledFont(.subheadline.weight(.semibold))
                .lineLimit(2)
            if let approval = job.waitingApproval {
                Text("APPROVAL NEEDED")
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(Color.conduitAttention)
                let asked = HermesApprovalText.description(approval.description).trimmingCharacters(in: .whitespacesAndNewlines)
                if !asked.isEmpty {
                    Text(verbatim: asked)
                        .scaledFont(.callout)
                }
                if !approval.command.isEmpty {
                    Text(verbatim: HermesApprovalText.command(approval.command))
                        .scaledFont(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
                HStack(spacing: 10) {
                    Button(role: .destructive) {
                        send { await jobs.answerJobApproval(job.id, choice: "deny") }
                    } label: {
                        Text("Reject")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        send { await jobs.answerJobApproval(job.id, choice: "once") }
                    } label: {
                        Label("Run", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if let question = job.waitingQuestion.flatMap({ HermesCallWaiting(clarify: $0)?.openQuestion }) {
                Text(verbatim: question.text)
                    .scaledFont(.callout)
                if question.choices.isEmpty {
                    Text("Answer in your own words.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(question.choices.enumerated()), id: \.offset) { index, choice in
                    Button {
                        if question.multiSelect {
                            if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
                        } else {
                            // The number picks it, as a spoken "two" does.
                            send { await jobs.answerJobQuestion(job.id, answer: String(index + 1)) }
                        }
                    } label: {
                        HStack {
                            Text(verbatim: "\(index + 1). \(choice.label)")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if question.multiSelect, picked.contains(index) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityAddTraits(question.multiSelect && picked.contains(index) ? .isSelected : [])
                }
                if question.multiSelect {
                    Button {
                        // "1, 3", as a spoken pick of several is sent.
                        let numbers = picked.sorted().map { String($0 + 1) }.joined(separator: ", ")
                        picked = []
                        send { await jobs.answerJobQuestion(job.id, answer: numbers) }
                    } label: {
                        Text("Send")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(picked.isEmpty)
                }
                // One that may go blank, as its card's Skip leaves it.
                if question.mayLeaveBlank {
                    Button {
                        picked = []
                        send { await jobs.answerJobQuestion(job.id, answer: nil) }
                    } label: {
                        Text("Leave blank")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassControl(cornerRadius: 16)
        // Picks belong to one question: the next in a batch starts clean.
        .onChange(of: job.waitingQuestion.flatMap { HermesCallWaiting(clarify: $0)?.openQuestion?.id }) { _, _ in picked = [] }
        .disabled(sending)
    }

    private func send(_ answer: @escaping @MainActor () async -> VoiceCallDecisionOutcome) {
        sending = true
        Task { @MainActor in
            _ = await answer()
            sending = false
        }
    }
}
