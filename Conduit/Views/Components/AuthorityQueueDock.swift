//
//  AuthorityQueueDock.swift
//  Conduit
//
//  Above the composer, on the gateway's own listener (the Webapp): the
//  chat's messages waiting their turn, each with Send now, Edit and Remove,
//  and a turn a gateway restart cut off, with Resend and Discard, since
//  nothing after it runs until one is chosen. On `hermes dashboard` the
//  same rows come from the notifier plugin (ChatLiveWork) and show without
//  buttons, since the dashboard serves none of the queue's verbs. AuthorityQueue.swift holds
//  the queue, AppState+AuthorityQueue.swift what the buttons do.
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
    @State private var editText = ""
    /// The rows' own height, so the dock is only as tall as they are, up
    /// to a cap past which they scroll and the composer stays in reach.
    @State private var rowsHeight: CGFloat = 0
    private static let maxRowsHeight: CGFloat = 240

    private var shows: Bool {
        if keptChat != nil { return store.sessionID != nil && !store.isEmpty }
        return openChatID != nil && appState.authorityQueueIsOpenChat(store.sessionID) && !store.isEmpty
    }

    var body: some View {
        Group {
            if shows {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(store.lost) { row in
                                lostCard(row)
                            }
                            ForEach(store.queued) { row in
                                queuedRow(row)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(rowsHeight, Self.maxRowsHeight))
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
        .onChange(of: store.notice) {
            if let notice = store.notice { UIAccessibility.post(notification: .announcement, argument: notice) }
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

    private var editingBinding: Binding<Bool> {
        Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })
    }

    // MARK: - A message waiting its turn

    private func queuedRow(_ row: QueuedPrompt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Queued")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: row.text)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if store.working.contains(row.admissionID) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
            } else if !store.readOnly {
                queuedMenu(row)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, store.readOnly ? 12 : 2)
        .frame(minHeight: store.readOnly ? 44 : nil)
        .padding(.vertical, 2)
        .conduitGlassControl(cornerRadius: 20, interactive: false)
    }

    private func queuedMenu(_ row: QueuedPrompt) -> some View {
        Menu {
            if row.canSendNow {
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
                    // The user's own words: the @mention note is rebuilt on save.
                    editText = BotMentions.strippingAnnotation(row.text)
                    editing = row
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
            }
            Button(role: .destructive) {
                Task {
                    if let keptChat { await appState.cancelKeptChatQueuedPrompt(keptChat, row) } else { await appState.cancelQueuedPrompt(row) }
                }
            } label: {
                Label("Remove from queue", systemImage: "xmark.circle")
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
                Text(verbatim: row.text)
                    .scaledFont(.subheadline)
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
