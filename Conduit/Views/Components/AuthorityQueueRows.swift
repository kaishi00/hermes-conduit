//
//  AuthorityQueueRows.swift
//  Conduit
//
//  The chat's waiting messages, in line order, as the queue dock shows
//  them above the composer and its Manage sheet shows them in full: the
//  user's own marked Queued, the gateway's marked Automated, and a run of
//  automated rows with the same words folded into one with its count,
//  every row kept and in its place (QueuedPromptGroup). AuthorityQueueDock
//  holds the summary and the Edit alert.
//

import SwiftUI
import Combine

/// How the dock's one line counts the queue.
enum AuthorityQueueText {
    static func counts(_ rows: [QueuedPrompt]) -> String {
        let automated = rows.filter(\.automated).count
        let yours = rows.count - automated
        if automated == 0 { return String(rows.count) }
        if yours == 0 { return AppLocalization.string("Automated: \(String(automated))", table: .chat) }
        return AppLocalization.string("Yours: \(String(yours)) · Automated: \(String(automated))", table: .chat)
    }

    static func spoken(_ rows: [QueuedPrompt]) -> String {
        "\(AppLocalization.string("Queued")), \(counts(rows))"
    }
}

/// The queue dock's Steer and Interrupt, the During a response setting's
/// alternates for one message, shown while that setting is Queue (desktop
/// does the same, desktop#2025).
enum AuthorityQueueAlternates {
    /// A waiting message as the queue shows it and Edit opens it: without
    /// the mention note, or what a call added for Hermes.
    static func shown(_ row: QueuedPrompt) -> String {
        VoicePromptText.shown(BotMentions.strippingAnnotation(row.text))
    }

    /// The words a Steer or Interrupt send carries: the user's own, without
    /// the files it named or the mention note, as Resend's. A call's request
    /// keeps what it carries for Hermes.
    static func words(_ row: QueuedPrompt) -> String {
        BotMentions.strippingAnnotation(MessageNormalizer.resendText(row.text))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Steer shows where Hermes steers the row itself or it has words to
    /// send; Interrupt where it has words. Only while a reply runs, as on
    /// desktop: with none, a row held behind a cut-off turn would only go to
    /// the back of the queue. Never on an automated row (the gateway's own)
    /// or under another busy mode, where Send now stays.
    static func offers(_ row: QueuedPrompt, busyMode: BusyInputMode, replyRunning: Bool) -> (steer: Bool, interrupt: Bool) {
        guard busyMode == .queue, replyRunning, !row.automated else { return (false, false) }
        let hasWords = !words(row).isEmpty
        return (row.canSendNow || hasWords, hasWords)
    }
}

struct AuthorityQueueRows: View {
    @ObservedObject var store: AuthorityQueueStore
    let appState: AppState
    var keptChat: BackgroundChat?
    /// Opens the dock's Edit alert for a row.
    let editing: (QueuedPrompt) -> Void
    /// Folded runs the user opened, by their first row.
    @State private var opened: Set<String> = []
    /// Whether this chat's reply runs, from its turn's own values: the turn
    /// isn't observed, and the dock redraws only on a queue change.
    @State private var replyRunning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(QueuedPromptGroup.grouped(store.queued)) { group in
                if group.count > 1, !opened.contains(group.id) {
                    row(group.first, count: group.count, group: group)
                } else {
                    ForEach(group.rows) { member in
                        row(member, count: 1, group: group.count > 1 ? group : nil)
                    }
                }
            }
        }
        .onReceive(turnStates) { replyRunning = $0.isRunning }
    }

    private func row(_ row: QueuedPrompt, count: Int, group: QueuedPromptGroup?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: row.automated ? "gearshape" : "clock")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(row.automated ? AppLocalization.string("Automated", table: .chat) : AppLocalization.string("Queued"))
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if count > 1 {
                        Text(verbatim: "×\(count)")
                            .scaledFont(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color.conduitAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.conduitAccent.opacity(0.15)))
                    }
                }
                Text(verbatim: AuthorityQueueAlternates.shown(row))
                    .typedTextFont(.subheadline, default: .subheadline)
                    .foregroundStyle(row.automated ? .secondary : .primary)
                    .lineLimit(2)
            }
            // Clear of the pill's edge once the words wrap or grow; one line
            // at the default size still fits beside the 44 pt menu.
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if store.working.contains(row.admissionID) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
            } else if !store.readOnly || group != nil {
                menu(row, count: count, group: group)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, store.readOnly && group == nil ? 12 : 2)
        .frame(minHeight: store.readOnly && group == nil ? 44 : nil)
        .padding(.vertical, 2)
        .conduitGlassControl(cornerRadius: 20, interactive: false)
    }

    private func menu(_ row: QueuedPrompt, count: Int, group: QueuedPromptGroup?) -> some View {
        Menu {
            if let group {
                if count > 1 {
                    Button {
                        opened.insert(group.id)
                    } label: {
                        Label(AppLocalization.string("Show Each", table: .chat), systemImage: "list.bullet")
                    }
                } else {
                    Button {
                        opened.remove(group.id)
                    } label: {
                        Label(AppLocalization.string("Fold Together", table: .chat), systemImage: "square.stack")
                    }
                }
            }
            if !store.readOnly {
                if count == 1 {
                    let alternates = AuthorityQueueAlternates.offers(row, busyMode: busyMode, replyRunning: replyRunning)
                    if alternates.steer {
                        Button {
                            Task { await send(row, as: .steer) }
                        } label: {
                            Label(BusyInputMode.steer.title, systemImage: "arrow.turn.down.right")
                        }
                    }
                    if alternates.interrupt {
                        Button {
                            Task { await send(row, as: .interrupt) }
                        } label: {
                            Label(BusyInputMode.interrupt.title, systemImage: "bolt")
                        }
                    }
                    if row.canSendNow, !alternates.steer {
                        Button {
                            Task {
                                if let keptChat { await appState.sendKeptChatQueuedPromptNow(keptChat, row) } else { await appState.sendQueuedPromptNow(row) }
                            }
                        } label: {
                            Label("Send now", systemImage: "arrow.up.circle")
                        }
                    }
                    if row.canEdit {
                        Button {
                            editing(row)
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                    }
                    Button(role: .destructive) {
                        remove([row])
                    } label: {
                        Label("Remove from queue", systemImage: "xmark.circle")
                    }
                } else if let group {
                    // The first stays: the goal's next turn still runs once.
                    Button(role: .destructive) {
                        remove(Array(group.rows.dropFirst()))
                    } label: {
                        Label(AppLocalization.string("Keep One, Remove the Rest", table: .chat), systemImage: "minus.circle")
                    }
                    Button(role: .destructive) {
                        remove(group.rows)
                    } label: {
                        Label(AppLocalization.string("Remove All", table: .chat), systemImage: "xmark.circle")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Queued message options"))
    }

    /// During a response for this chat: the open chat's, or a kept chat's own.
    private var busyMode: BusyInputMode {
        if let keptChat { return appState.keptChatBusyInputMode(keptChat) }
        return appState.chatBusyInputMode
    }

    /// This chat's turn as it changes: the chat on screen's, or a kept chat's own.
    private var turnStates: AnyPublisher<TurnState, Never> {
        (keptChat?.state ?? appState.chatOnScreen).turnStateValues
    }

    private func send(_ row: QueuedPrompt, as mode: BusyInputMode) async {
        if let keptChat {
            await appState.sendKeptChatQueuedPrompt(keptChat, row, as: mode)
        } else {
            await appState.sendQueuedPrompt(row, as: mode)
        }
    }

    private func remove(_ rows: [QueuedPrompt]) {
        // Bound to the chat the batch began in, whichever opens meanwhile.
        Task {
            if let keptChat {
                await appState.cancelKeptChatQueuedPrompts(keptChat, rows)
            } else {
                await appState.cancelQueuedPrompts(rows)
            }
        }
    }
}

/// The whole queue in a sheet of its own, scrolling apart from the chat.
struct AuthorityQueueSheet: View {
    @ObservedObject var store: AuthorityQueueStore
    let appState: AppState
    var keptChat: BackgroundChat?
    let editing: (QueuedPrompt) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: AuthorityQueueText.counts(store.queued))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    AuthorityQueueRows(store: store, appState: appState, keptChat: keptChat, editing: editing)
                    if let notice = store.notice {
                        Text(verbatim: notice)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(16)
            }
            .navigationTitle(Text(AppLocalization.string("Queued Messages", table: .chat)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
