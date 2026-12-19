//
//  GuestChatView.swift
//  Conduit
//
//  A guest's chat (Chat mockup): the page from the owner, this device's own
//  turns as they stream, approvals and questions, and a text composer whose
//  Send becomes Stop while a reply runs. Stage 2 is text only.
//

import SwiftUI

struct GuestChatView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: GuestChatModel
    @State private var draft = ""
    @State private var questionAnswer = ""

    init(model: @autoclosure @escaping () -> GuestChatModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if model.more {
                            Button(AppLocalization.string("Show earlier messages", table: .rooms)) {
                                Task { await model.loadEarlier() }
                            }
                            .scaledFont(.footnote)
                            .frame(maxWidth: .infinity)
                        }
                        ForEach(model.messages) { message in
                            GuestMessageRow(message: message, author: model.authorName(message), owner: model.ownerName)
                        }
                        ForEach(model.turns) { turn in
                            GuestTurnRow(model: model, turn: turn, questionAnswer: $questionAnswer)
                                .id(turn.id)
                        }
                        if let notice = model.notice {
                            Text(verbatim: notice)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("guest.chat.notice")
                        }
                    }
                    .padding(16)
                }
                .onChange(of: model.turns.last?.id) { _, last in
                    if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                }
            }
            composer
        }
        .background(ConduitBackdrop())
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    GuestBotAvatar(bot: model.bot, index: model.session.access.bots.firstIndex(of: model.bot) ?? 0, size: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: model.bot.name).scaledFont(.subheadline.weight(.semibold))
                        if model.isShared {
                            Text(verbatim: String(format: AppLocalization.string("Shared with %@", table: .rooms), model.ownerName))
                                .scaledFont(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await model.tick()
            }
        }
        .onChange(of: model.closed) { _, closed in
            if closed { dismiss() }
        }
        .confirmationDialog(
            Text(verbatim: model.retryAsk?.question ?? ""),
            isPresented: Binding(get: { model.retryAsk != nil }, set: { if !$0 { model.retryAsk = nil } }),
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Retry")) {
                let turn = model.retryAsk?.turn
                Task { await model.confirmRetry(turn) }
            }
            Button(AppLocalization.string("Cancel"), role: .cancel) { model.retryAsk = nil }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField(text: $draft, axis: .vertical) {
                Text(verbatim: String(format: AppLocalization.string("Message %@", table: .rooms), model.bot.name))
            }
            .lineLimit(1...6)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityIdentifier("guest.composer")
            if model.runningTurn != nil {
                Button {
                    Task { await model.stop() }
                } label: {
                    Image(systemName: "stop.circle.fill").scaledFont(.title)
                }
                .accessibilityLabel(Text(AppLocalization.string("Stop")))
                .accessibilityIdentifier("guest.stop")
            } else {
                Button {
                    let text = draft
                    draft = ""
                    Task {
                        // Refused (busy, too long, unreachable): the words go back in the box to send again.
                        if !(await model.send(text)), draft.isEmpty { draft = text }
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").scaledFont(.title)
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.sending)
                .accessibilityLabel(Text(AppLocalization.string("Send")))
                .accessibilityIdentifier("guest.send")
            }
        }
        .tint(.conduitAccent)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// A message from the page: user messages labeled with who wrote them.
struct GuestMessageRow: View {
    let message: GuestMessage
    let author: String?
    let owner: String

    var body: some View {
        VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 4) {
            if message.role == "user", let author {
                HStack(spacing: 4) {
                    Text(verbatim: author)
                    Text(verbatim: "·")
                    Text(message.at, style: .relative)
                }
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            }
            MarkdownText(source: message.text)
                .padding(message.role == "user" ? 10 : 0)
                .background(message.role == "user" ? AnyShapeStyle(Color.conduitAccent.opacity(0.18)) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if message.truncated {
                Text(verbatim: String(format: AppLocalization.string("(shortened: open on %@'s computer for the rest)", table: .rooms), owner))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
    }
}

/// One of this device's messages and its reply.
struct GuestTurnRow: View {
    @ObservedObject var model: GuestChatModel
    let turn: GuestChatModel.Turn
    @Binding var questionAnswer: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The page above already shows the message: only the reply is drawn.
            if !turn.wordsOnPage {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(AppLocalization.string("You")).scaledFont(.caption).foregroundStyle(.secondary)
                    MarkdownText(source: turn.text)
                        .padding(10)
                        .background(Color.conduitAccent.opacity(0.18), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            reply
            if let prompt = model.openPrompt(turn.id) {
                promptCard(prompt)
            }
        }
    }

    @ViewBuilder
    private var reply: some View {
        switch model.reply(turn.id) {
        case .takingAMoment:
            Text(verbatim: GuestChatModel.takingAMoment(bot: model.bot.name))
                .scaledFont(.footnote).foregroundStyle(.secondary)
        case .arriving(let text):
            if text.isEmpty { ProgressView() } else { MarkdownText(source: text, isStreaming: true) }
        case .checking(let text, let canCheckAgain):
            if !text.isEmpty { MarkdownText(source: text) }
            HStack {
                Text(AppLocalization.string("Checking on this reply…", table: .rooms)).scaledFont(.footnote).foregroundStyle(.secondary)
                if canCheckAgain {
                    Button(AppLocalization.string("Check again")) { model.checkAgain(turn.id) }.scaledFont(.footnote)
                }
            }
        case .done(let text):
            MarkdownText(source: text)
        case .didntFinish(let text, let tools):
            if !text.isEmpty { MarkdownText(source: text) }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: GuestChatModel.didntFinish).scaledFont(.footnote.weight(.semibold))
                ForEach(tools, id: \.self) { line in
                    Text(verbatim: line).scaledFont(.footnote).foregroundStyle(.secondary)
                }
                if !turn.retried {
                    Button(AppLocalization.string("Retry")) { Task { await model.retry(turn.id) } }
                        .scaledFont(.footnote)
                        .accessibilityIdentifier("guest.retry")
                }
            }
        case .refused(let words):
            Text(verbatim: words).scaledFont(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func promptCard(_ prompt: GuestTranscript.Prompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if prompt.kind == "approval" {
                Text(AppLocalization.string("APPROVAL NEEDED"))
                    .scaledFont(.caption.weight(.bold))
                    .foregroundStyle(.orange)
            }
            Text(verbatim: prompt.text).scaledFont(.subheadline)
            if prompt.kind == "approval" {
                Text(AppLocalization.string("You started this, so it's yours to approve.", table: .rooms))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(AppLocalization.string("Allow once", table: .rooms)) { answer(prompt, "once") }
                    if GuestChatModel.offersAlways(prompt) {
                        Button(AppLocalization.string("Always allow")) { answer(prompt, "always") }
                    }
                    Button(AppLocalization.string("Deny"), role: .destructive) { answer(prompt, "deny") }
                }
                .buttonStyle(.bordered)
            } else if prompt.choices.isEmpty {
                HStack {
                    TextField(text: $questionAnswer) { Text(AppLocalization.string("Your answer", table: .rooms)) }
                        .textFieldStyle(.roundedBorder)
                    Button(AppLocalization.string("Send")) {
                        let text = String(questionAnswer.prefix(2000))
                        questionAnswer = ""
                        answer(prompt, text)
                    }
                    .disabled(questionAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                ForEach(prompt.choices, id: \.self) { choice in
                    Button(choice) { answer(prompt, choice) }.buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func answer(_ prompt: GuestTranscript.Prompt, _ choice: String) {
        Task { await model.answer(prompt: prompt.id, choice: choice) }
    }
}
