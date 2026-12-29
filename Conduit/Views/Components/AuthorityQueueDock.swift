//
//  AuthorityQueueDock.swift
//  Conduit
//
//  Above the composer, on the gateway's own listener (the Webapp): the
//  chat's messages waiting their turn, each with Send now, Edit and Remove
//  (Steer and Interrupt in place of Send now while During a response is Queue),
//  and a turn a gateway restart cut off, with Resend and Discard, since
//  nothing after it runs until one is chosen. On `hermes dashboard` the
//  same rows come from the notifier plugin (ChatLiveWork) and show without
//  buttons, since the dashboard serves none of the queue's verbs. AuthorityQueue.swift holds
//  the queue, AppState+AuthorityQueue.swift what the buttons do.
//
//  Past one waiting message the dock is one line: Queued, with how many are
//  the user's and how many the gateway queued (a goal's next turn, a
//  background result). Tapping it shows the rows above the composer, a run
//  of automated rows with the same words folded into one with its count;
//  the choice is remembered. Manage opens the whole queue in a sheet of its
//  own. A cut-off turn always shows in full, since nothing runs until it's
//  settled (Abdullah's report, 2026-12-10).
//

import SwiftUI

struct AuthorityQueueDock: View {
    @ObservedObject var store: AuthorityQueueStore
    let appState: AppState
    /// The open chat: passed so the dock redraws when another opens.
    let openChatID: String?
    /// A chat beside the open one (the pane, the Work panel's workstream,
    /// a chat window): its own queue, acted on in that chat (Eric
    /// 2026-12-05, the pane's full composer). Nil: the chat on screen's.
    var keptChat: BackgroundChat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editing: QueuedPrompt?
    /// Queued edit chosen inside `AuthorityQueueSheet`, promoted to `editing`
    /// once the sheet finishes dismissing so the alert never races it.
    @State private var pendingEdit: QueuedPrompt?
    @State private var editText = ""
    /// The rows' own height, so the dock is only as tall as they are, up
    /// to a cap past which they scroll and the composer stays in reach.
    @State private var rowsHeight: CGFloat = 0
    private static let maxRowsHeight: CGFloat = 200
    /// The rows show above the composer, or only the one-line summary
    /// (past one waiting message). Remembered for every chat.
    @AppStorage(AuthorityQueueDock.expandedKey) private var expanded = false
    /// The whole queue, in a sheet of its own.
    @State private var managing = false
    static let expandedKey = "authorityQueueDock.expanded"

    private var shows: Bool {
        if keptChat != nil { return store.sessionID != nil && !store.isEmpty }
        return openChatID != nil && appState.authorityQueueIsOpenChat(store.sessionID) && !store.isEmpty
    }

    var body: some View {
        Group {
            if shows {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.lost) { row in
                        lostCard(row)
                    }
                    if store.queued.count == 1 {
                        // One waiting message shows as itself, its actions in reach.
                        AuthorityQueueRows(store: store, appState: appState, keptChat: keptChat, editing: startEditing)
                    } else if !store.queued.isEmpty {
                        summaryBar
                        if expanded {
                            ScrollView {
                                AuthorityQueueRows(store: store, appState: appState, keptChat: keptChat, editing: startEditing)
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(height: min(rowsHeight, Self.maxRowsHeight))
                            .transition(.opacity)
                        }
                    }
                    if let notice = store.notice {
                        Text(verbatim: notice)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 12)
        .padding(.bottom, shows ? 6 : 0)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: store.rows)
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: expanded)
        .onChange(of: store.notice) {
            if let notice = store.notice { UIAccessibility.post(notification: .announcement, argument: notice) }
        }
        .onChange(of: store.queued.isEmpty) {
            if store.queued.isEmpty {
                pendingEdit = nil
                managing = false
            }
        }
        .sheet(isPresented: $managing, onDismiss: {
            guard let row = pendingEdit else { return }
            pendingEdit = nil
            editing = row
        }) {
            AuthorityQueueSheet(store: store, appState: appState, keptChat: keptChat, editing: startEditing)
        }
        .alert("Edit queued message", isPresented: editingBinding) {
            TextField("Message", text: $editText, axis: .vertical)
            Button("Save") {
                guard let row = editing else { return }
                let text = editText
                Task {
                    if let keptChat { await appState.editKeptChatQueuedPrompt(keptChat, row, text: text) } else { await appState.editQueuedPrompt(row, text: text) }
                }
            }
            .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It goes to the back of the line. To withdraw it, use Remove from queue.")
        }
    }

    private func startEditing(_ row: QueuedPrompt) {
        // The user's own words: the @mention note is rebuilt on save.
        editText = AuthorityQueueAlternates.shown(row)
        // Out of the sheet first: promote `pendingEdit` in the sheet's
        // onDismiss so the alert shows cleanly over the chat.
        if managing {
            pendingEdit = row
            managing = false
        } else {
            editing = row
        }
    }

    // MARK: - The one-line summary

    private var summaryBar: some View {
        HStack(spacing: 4) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "clock")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Queued")
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(verbatim: AuthorityQueueText.counts(store.queued))
                        .scaledFont(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: AuthorityQueueText.spoken(store.queued)))
            .accessibilityAddTraits(expanded ? .isSelected : [])
            .accessibilityHint(Text(AppLocalization.string("Shows or hides the queued messages above the message field.", table: .chat)))
            Button {
                managing = true
            } label: {
                Text(AppLocalization.string("Manage", table: .chat))
                    .scaledFont(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.conduitAccent)
            .accessibilityHint(Text(AppLocalization.string("Opens the waiting messages.", table: .chat)))
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .conduitGlassControl(cornerRadius: 20, interactive: false)
    }

    private var editingBinding: Binding<Bool> {
        Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })
    }

    // MARK: - A turn a restart cut off

    /// Whether the cut-off turn had words of its own, past its files.
    private func hasWordsToResend(_ row: QueuedPrompt) -> Bool {
        !BotMentions.strippingAnnotation(MessageNormalizer.visibleUserText(row.text)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func lostCard(_ row: QueuedPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Hermes restarted before it finished this.", systemImage: "exclamationmark.arrow.circlepath")
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            if !row.text.isEmpty {
                Text(verbatim: AuthorityQueueAlternates.shown(row))
                    .typedTextFont(.subheadline, default: .subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            if store.readOnly {
                // `hermes dashboard` can't discard it: the gateway's own apps can.
                Text(AppLocalization.string("Messages after it wait until it’s discarded in the Webapp or Hermes Desktop.", table: .chat))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("Messages after it wait until you choose.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            if hasWordsToResend(row), !store.readOnly {
                Text("Resend sends the words only, without any files.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !store.readOnly { HStack(spacing: 10) {
                if store.working.contains(row.admissionID) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minHeight: 44)
                } else {
                    if hasWordsToResend(row) {
                        Button {
                            Task {
                                if let keptChat { await appState.resendKeptChatLostPrompt(keptChat, row) } else { await appState.resendLostPrompt(row) }
                            }
                        } label: {
                            Text("Resend")
                                .scaledFont(.subheadline.weight(.semibold))
                                .frame(minHeight: 44)
                                .padding(.horizontal, 14)
                        }
                        .buttonStyle(.plain)
                        .conduitGlassControl(cornerRadius: 22, tint: .conduitAccent.opacity(0.16))
                        .accessibilityHint(Text("Sends these words again as a new message, without any files it had."))
                    }
                    Button {
                        Task {
                            if let keptChat { await appState.discardKeptChatLostPrompt(keptChat, row) } else { await appState.discardLostPrompt(row) }
                        }
                    } label: {
                        Text("Discard")
                            .scaledFont(.subheadline.weight(.semibold))
                            .frame(minHeight: 44)
                            .padding(.horizontal, 14)
                    }
                    .buttonStyle(.plain)
                    .conduitGlassControl(cornerRadius: 22)
                    .accessibilityHint(Text("Lets the messages waiting behind it go on."))
                }
            } }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassControl(cornerRadius: 20, interactive: false)
        .accessibilityElement(children: .contain)
    }
}
