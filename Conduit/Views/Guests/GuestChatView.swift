//
//  GuestChatView.swift
//  Conduit
//
//  A guest's chat (Chat mockup): the page from the owner, this device's own
//  turns as they stream, approvals and questions, and a text composer whose
//  Send becomes Stop while a reply runs. Stage 3 adds pictures, files, voice
//  messages and cards (GuestMessageMedia, GuestComposer).
//

import SwiftUI

struct GuestChatView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: GuestChatModel
    @State private var draft = ""
    @State private var questionAnswer = ""

    @State private var call: GuestCallKind?
    /// Told a new chat's id once the owner's Hermes has made it.
    private let named: (String) -> Void

    init(model: @autoclosure @escaping () -> GuestChatModel, call: GuestCallKind? = nil,
         named: @escaping (String) -> Void = { _ in }) {
        self.named = named
        _call = State(initialValue: call)
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(model.messages) { message in
                            if model.earlier.contains(message.id) {
                                Button(AppLocalization.string("Show earlier messages", table: .rooms)) {
                                    Task { await model.loadEarlier(before: message.id) }
                                }
                                .disabled(model.loadingPage)
                                .scaledFont(.footnote)
                                .frame(maxWidth: .infinity)
                            }
                            GuestMessageRow(message: message, author: model.authorName(message), owner: model.ownerName,
                                            downloads: model.downloads, chat: model.chat ?? "new", canSend: canSendCards,
                                            send: sendFollowUp)
                        }
                        ForEach(model.turns) { turn in
                            GuestTurnRow(model: model, turn: turn, questionAnswer: $questionAnswer, classic: call != nil)
                                .id(turn.id)
                        }
                        if let notice = model.notice {
                            Text(verbatim: notice)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("guest.chat.notice")
                                .id("guest.chat.notice")
                        }
                    }
                    .padding(16)
                }
                .onChange(of: model.turns.last?.id) { _, last in
                    if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                }
                // Why something didn't go, or a paste was left out, is under the last message: brought into view.
                .onChange(of: model.noticesGiven) { _, _ in
                    guard model.notice != nil else { return }
                    // Once the row is in the list: this change is what puts it there.
                    Task { withAnimation { proxy.scrollTo("guest.chat.notice", anchor: .bottom) } }
                }
            }
            switch call {
            case .classic: GuestClassicBar(model: model) { call = nil }
            case .live: GuestLiveBar(model: model) { call = nil }
            case nil: GuestComposer(model: model, draft: $draft)
            }
        }
        .background(ConduitBackdrop())
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    GuestBotAvatar(bot: model.bot, index: model.session.access.bots.firstIndex(where: { $0.id == model.bot.id }) ?? 0,
                                   size: 28, downloads: model.downloads)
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
        .task {
            await model.load()
            model.learnWhoStartedIt()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await model.tick()
            }
        }
        .onChange(of: model.chat) { _, chat in
            if let chat, chat != "new" { named(chat) }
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

    /// A card's follow-up or button can go: no reply running and no send waiting.
    private var canSendCards: Bool { call == nil && model.runningTurn == nil && !model.sending }

    /// A card's follow-up or button: sent as the guest's own message.
    private func sendFollowUp(_ text: String) {
        Task { await model.send(text: text, uploads: [], voice: nil) }
    }
}

/// A message from the page: user messages labeled with who wrote them.
struct GuestMessageRow: View {
    let message: GuestMessage
    let author: String?
    let owner: String
    var downloads: GuestDownloads? = nil
    var chat: String = "new"
    var canSend: Bool = false
    var send: @MainActor (String) -> Void = { _ in }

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
            if !message.text.isEmpty {
                MarkdownText(source: message.text)
                    .padding(message.role == "user" ? 10 : 0)
                    .background(message.role == "user" ? AnyShapeStyle(Color.conduitAccent.opacity(0.18)) : AnyShapeStyle(.clear),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if !message.files.isEmpty || message.missingPictures > 0 {
                GuestFilesView(files: message.files, missingPictures: message.missingPictures, downloads: downloads)
            }
            if let cards = message.cards {
                GuestCardsView(cards: cards, chat: chat, canSend: canSend, send: send)
            }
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
    let classic: Bool

    private var retryTitle: String {
        model.session.sentTurns[turn.id]?.classic == nil ? AppLocalization.string("Retry")
            : AppLocalization.string("Retry as text", table: .rooms)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The page above already shows the message: only the reply is drawn.
            if !turn.wordsOnPage {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(AppLocalization.string("You")).scaledFont(.caption).foregroundStyle(.secondary)
                    if !turn.text.isEmpty {
                        MarkdownText(source: turn.text)
                            .padding(10)
                            .background(Color.conduitAccent.opacity(0.18), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    // Keyed by upload: two pictures are both "Photo.jpg".
                    ForEach(turn.files.map { ($0.upload, $0.name, false) } + [turn.voice].compactMap { $0 }.map { ($0.upload, $0.name, true) },
                            id: \.0) { item in
                        Label {
                            Text(verbatim: PastedText.shownName(item.1)).lineLimit(1)
                        } icon: {
                            Image(systemName: item.2 ? "waveform" : "paperclip")
                        }
                        .scaledFont(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.conduitAccent.opacity(0.12), in: Capsule())
                    }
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
        case .done(let text, let files, let cards):
            if !text.isEmpty { MarkdownText(source: text) }
            if !files.isEmpty { GuestFilesView(files: files, downloads: model.downloads) }
            if let cards {
                GuestCardsView(cards: cards, chat: model.chat ?? "new", canSend: !classic && model.runningTurn == nil && !model.sending) { text in
                    Task { await model.send(text: text, uploads: [], voice: nil) }
                }
            }
        case .didntFinish(let text, let tools):
            if !text.isEmpty { MarkdownText(source: text) }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: GuestChatModel.didntFinish).scaledFont(.footnote.weight(.semibold))
                ForEach(tools, id: \.self) { line in
                    Text(verbatim: line).scaledFont(.footnote).foregroundStyle(.secondary)
                }
                if !classic && !turn.retried {
                    Button(retryTitle) { Task { await model.retry(turn.id) } }
                        .scaledFont(.footnote)
                        .accessibilityIdentifier("guest.retry")
                }
            }
        case .notSent(let text):
            if !text.isEmpty { MarkdownText(source: text) }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: GuestChatModel.notSent).scaledFont(.footnote.weight(.semibold))
                if !classic && !turn.retried {
                    Button(retryTitle) { Task { await model.retry(turn.id) } }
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
                        // The typed answer stays until the owner takes it.
                        Task { if await model.answer(prompt: prompt.id, choice: text), questionAnswer == text { questionAnswer = "" } }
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
