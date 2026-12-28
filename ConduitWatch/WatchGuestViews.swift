//
//  WatchGuestViews.swift
//  Conduit Watch
//
//  The bots others share with this Watch's wearer (WatchGuests): a list on
//  Home, each bot's chats, a chat to ask in and hear the reply, and the
//  guest's own reminders. Words are dictated or typed with the system's own
//  input. An approval takes a tap on its button, never a voice or a gesture.
//  A Live call is WatchGuestLiveView's; nothing here uses the owner's.
//

import AVFAudio
import SwiftUI

/// Home's part: every shared bot under its owner's name, which tells two
/// bots of one name apart, and what's still to do for an owner not here yet.
struct WatchGuestSection: View {
    @ObservedObject var guests: WatchGuests
    @Environment(\.watchAccent) private var accent

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if guests.locked {
                note(String(localized: "Unlock your Watch to see the bots shared with you."))
            }
            ForEach(guests.joined) { access in
                if let session = guests.sessions[access.ownerInbox] {
                    WatchGuestOwner(guests: guests, session: session)
                }
            }
            // Locked, nothing is known of them: never "ended".
            ForEach(guests.locked ? [] : guests.offers.filter { guests.sessions[$0.owner] == nil }, id: \.owner) { offer in
                Text(verbatim: offer.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                switch guests.waits[offer.owner] {
                case .joining?:
                    HStack { ProgressView().frame(width: 20, height: 20); note(String(localized: "Setting up on your Watch…")) }
                case .needsPhone?:
                    note(String(localized: "Bring your iPhone near once to finish. Conduit on it lets this Watch in."))
                    again
                case .failed(let code)?:
                    note(code == "off"
                        ? String(localized: "Turn on Apple Watch in Conduit's guest settings on your iPhone.")
                        : String(localized: "Couldn't finish setting up. Check your connection and try again."))
                    again
                case nil:
                    // Ended here while the iPhone's switch is still on: only the switch brings it back.
                    note(String(localized: "This Watch's access has ended. To use it again, turn Apple Watch off and on in Conduit's guest settings on your iPhone."))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var again: some View { Button("Try again") { guests.retry() } }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.caption2).foregroundStyle(.secondary)
    }
}

private struct WatchGuestOwner: View {
    @ObservedObject var guests: WatchGuests
    @ObservedObject var session: GuestSession
    @Environment(\.watchAccent) private var accent

    var body: some View {
        Text("Shared by \(session.access.ownerName)")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        let bots = session.access.bots.filter(\.isUsable)
        if bots.isEmpty {
            Text("No bots shared").font(.caption2).foregroundStyle(.secondary)
        }
        ForEach(bots) { bot in
            NavigationLink {
                WatchGuestBotView(guests: guests, session: session, bot: bot)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(accent).frame(width: 22)
                    Text(verbatim: bot.name).font(.body.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(WatchCard())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("\(bot.name), shared by \(session.access.ownerName)"))
        }
        NavigationLink {
            WatchGuestOwnerView(guests: guests, session: session)
        } label: {
            Label("Reminders and access", systemImage: "ellipsis.circle").font(.footnote)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
    }
}

/// One owner's reminders, and taking this Watch out.
private struct WatchGuestOwnerView: View {
    @ObservedObject var guests: WatchGuests
    @ObservedObject var session: GuestSession
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [GuestReminderRow]?
    @State private var problem: String?
    @State private var changing: String?
    @State private var deleting: GuestReminderRow?
    @State private var removing = false
    @State private var asksRemoval = false

    var body: some View {
        List {
            if session.access.takesReminders {
                Section("Reminders") {
                    if let problem { Text(verbatim: problem).font(.caption2).foregroundStyle(Color.watchAttention) }
                    if let rows {
                        if rows.isEmpty { Text("Ask a bot to remind you of something.").font(.caption2).foregroundStyle(.secondary) }
                        ForEach(rows) { row in reminder(row) }
                    } else if problem == nil {
                        ProgressView()
                    }
                }
            }
            Section {
                Button("Remove from this Watch", role: .destructive) { asksRemoval = true }
                    .disabled(removing)
            } footer: {
                Text("Your iPhone keeps its access and your chats.")
            }
        }
        .navigationTitle(Text(verbatim: session.access.ownerName))
        .watchBackdrop()
        // Again when one came round or the bots changed: a list from before is another grant's.
        .task(id: session.remindersKey) { await change { try await session.reminders() } }
        .confirmationDialog("Remove from this Watch", isPresented: $asksRemoval) {
            Button("Remove", role: .destructive) {
                removing = true
                Task {
                    await guests.remove(session.access.ownerInbox)
                    dismiss()
                }
            }
        }
        .confirmationDialog("Delete this reminder?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { row in
            Button("Delete", role: .destructive) { act(row) { try await session.deleteReminder(id: row.id) } }
        }
        .onChange(of: session.revoked) { _, revoked in if revoked { dismiss() } }
    }

    private func reminder(_ row: GuestReminderRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.text)
            if let when = GuestReminders.whenText(for: row) {
                Text(verbatim: when).font(.caption2).foregroundStyle(.secondary)
            }
            if let rule = GuestReminders.repeatText(for: row) {
                Text(verbatim: rule).font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                Button { act(row) { row.paused ? try await session.resumeReminder(id: row.id) : try await session.pauseReminder(id: row.id) } } label: {
                    Image(systemName: row.paused ? "play.fill" : "pause.fill")
                }
                .accessibilityLabel(row.paused ? Text("Resume") : Text("Pause"))
                Button(role: .destructive) { deleting = row } label: { Image(systemName: "trash") }
                    .accessibilityLabel(Text("Delete"))
            }
            .buttonStyle(.bordered)
            .disabled(changing != nil)
        }
    }

    private func act(_ row: GuestReminderRow, _ work: @escaping () async throws -> GuestRemindersList) {
        guard changing == nil else { return }
        changing = row.id
        Task {
            await change(work)
            changing = nil
        }
    }

    private func change(_ work: () async throws -> GuestRemindersList) async {
        guard session.access.takesReminders else { return }
        let grant = session.grantGeneration
        do {
            let list = try await work()
            guard grant == session.grantGeneration else { return }
            rows = list.reminders
            problem = nil
        } catch let error as GuestRequestError {
            if error.code == "gone" { rows = (try? await session.reminders())?.reminders ?? rows }
            problem = GuestReminders.refusal(error.code, owner: session.access.ownerName)
        } catch {}
    }
}

/// A shared bot: a new chat, or one of its chats this guest may read.
private struct WatchGuestBotView: View {
    let guests: WatchGuests
    @ObservedObject var session: GuestSession
    let bot: GuestBot
    @Environment(\.dismiss) private var dismiss
    @State private var chats: [GuestChatRow]?
    @State private var failed = false

    var body: some View {
        List {
            NavigationLink {
                WatchGuestChatView(session: session, bot: bot, chat: nil, isShared: false)
            } label: {
                Label("New chat", systemImage: "plus.bubble")
            }
            // As it stands now, not as it was when this opened. Calls get no network on watchOS 10.
            if WatchVoiceCall.callsWork, session.access.takesWatchLive, session.access.bots.first(where: { $0.id == bot.id })?.live == true {
                NavigationLink {
                    WatchGuestLiveView(guests: guests, session: session, bot: bot)
                } label: {
                    Label(String(localized: "Live call with \(bot.name)"), systemImage: "waveform")
                }
            }
            if let chats {
                ForEach(chats.prefix(20)) { chat in
                    NavigationLink {
                        WatchGuestChatView(session: session, bot: bot, chat: chat.id, isShared: !chat.mine)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: chat.title.isEmpty ? bot.name : chat.title).lineLimit(2)
                            if case .guest(_, let name) = chat.startedBy, !chat.mine, !name.isEmpty {
                                Text("Started by \(name)").font(.caption2).foregroundStyle(.secondary)
                            } else if chat.startedBy == .owner {
                                Text("Started by \(session.access.ownerName)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if failed {
                Text("Couldn't load the chats.").font(.caption2).foregroundStyle(.secondary)
                Button("Try again") { Task { await load() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(Text(verbatim: bot.name))
        .watchBackdrop()
        .task(id: "\(session.grantGeneration):\(session.turnsClosed)") { await load() }
        // Taken back, or shared anew, while it was open: these are another grant's chats.
        .onChange(of: session.share(of: bot.id)) { _, _ in dismiss() }
        .onChange(of: session.revoked) { _, revoked in if revoked { dismiss() } }
    }

    private func load() async {
        failed = false
        do { chats = try await session.chats(bot: bot.id) } catch { failed = chats == nil }
    }
}

private struct WatchGuestChatView: View {
    @StateObject private var model: GuestChatModel
    @StateObject private var voice = WatchGuestReader()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(session: GuestSession, bot: GuestBot, chat: String?, isShared: Bool) {
        _model = StateObject(wrappedValue: GuestChatModel(session: session, bot: bot, chat: chat, isShared: isShared))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.isShared {
                        Text("Others can read this chat.").font(.caption2).foregroundStyle(.secondary)
                    }
                    ForEach(model.messages.suffix(20)) { message in page(message) }
                    ForEach(model.turns) { turn in
                        if !turn.wordsOnPage { said(turn.text) }
                        answer(turn)
                    }
                    if let notice = model.notice {
                        Text(verbatim: notice).font(.caption2).foregroundStyle(Color.watchAttention)
                    }
                    // Words a refused send gave back: sent again only by a tap.
                    if let words = model.unsent.last {
                        said(words)
                        Button("Retry") {
                            guard let words = model.takeUnsent(newest: true) else { return }
                            ask(words)
                        }
                        .disabled(busy)
                    }
                    controls.id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.turns.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.messages.last?.id) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
        .navigationTitle(Text(verbatim: model.bot.name))
        .watchBackdrop()
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.load()
            while !Task.isCancelled {
                await model.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { voice.stop() } }
        .onChange(of: model.closed) { _, closed in if closed { leave() } }
        .onChange(of: model.session.revoked) { _, revoked in if revoked { leave() } }
        .onDisappear { voice.stop() }
        .confirmationDialog(Text(verbatim: model.retryAsk?.question ?? ""), isPresented: Binding(
            get: { model.retryAsk != nil }, set: { if !$0 { model.retryAsk = nil } }), titleVisibility: .visible, presenting: model.retryAsk) { ask in
            Button("Retry") { Task { await model.confirmRetry(ask.turn) } }
        }
    }

    private var busy: Bool { model.sending || model.runningTurn != nil || model.closed }

    private func leave() {
        voice.stop()
        dismiss()
    }

    private func ask(_ words: String) {
        voice.stop()
        Task { if await model.send(words) == false { model.keepUnsent(words) } }
    }

    @ViewBuilder private var controls: some View {
        if model.runningTurn != nil {
            Button("Stop", role: .destructive) { Task { await model.stop() } }
        } else {
            TextFieldLink(prompt: Text("Ask \(model.bot.name)")) {
                Label("Ask \(model.bot.name)", systemImage: "mic.fill").frame(maxWidth: .infinity)
            } onSubmit: { words in
                guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                ask(words)
            }
            .disabled(busy)
        }
    }

    private func said(_ text: String) -> some View {
        Text(verbatim: text)
            .padding(8)
            .background(WatchCard())
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func page(_ message: GuestMessage) -> some View {
        if message.role == "user" {
            VStack(alignment: .trailing, spacing: 2) {
                if let author = model.authorName(message) { Text(verbatim: author).font(.caption2).foregroundStyle(.secondary) }
                said(message.text)
            }
        } else {
            reply(message.text, id: "m\(message.id)", more: message.truncated || !message.files.isEmpty || message.cards != nil)
        }
    }

    @ViewBuilder private func answer(_ turn: GuestChatModel.Turn) -> some View {
        switch model.reply(turn.id) {
        case .takingAMoment:
            Text(verbatim: GuestChatModel.takingAMoment(bot: model.bot.name)).font(.caption2).foregroundStyle(.secondary)
        case .arriving(let text):
            if text.isEmpty { ProgressView() } else { Text(verbatim: text) }
        case .checking(let text, let again):
            if !text.isEmpty { Text(verbatim: text) }
            Text("Checking on this reply…").font(.caption2).foregroundStyle(.secondary)
            if again { Button("Check again") { model.checkAgain(turn.id) } }
        case .done(let text, let files, let cards):
            reply(text, id: turn.id, more: !files.isEmpty || cards != nil)
        case .didntFinish(let text, let tools):
            if !text.isEmpty { Text(verbatim: text) }
            Text(verbatim: ([GuestChatModel.didntFinish] + tools).joined(separator: "\n")).font(.caption2).foregroundStyle(Color.watchAttention)
            retry(turn)
        case .refused(let words):
            Text(verbatim: words).font(.caption2).foregroundStyle(Color.watchAttention)
        case .notSent:
            Text(verbatim: GuestChatModel.notSent).font(.caption2).foregroundStyle(Color.watchAttention)
            retry(turn)
        }
        if let prompt = model.openPrompt(turn.id) {
            WatchGuestPrompt(model: model, prompt: prompt).id(prompt.id)
        }
    }

    @ViewBuilder private func retry(_ turn: GuestChatModel.Turn) -> some View {
        if !turn.retried { Button("Retry") { Task { await model.retry(turn.id) } }.disabled(busy) }
    }

    @ViewBuilder private func reply(_ text: String, id: String, more: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !text.isEmpty {
                Text(verbatim: text)
                Button { voice.toggle(text, id: id) } label: {
                    Image(systemName: voice.reading == id ? "stop.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(voice.reading == id ? Text("Stop reading") : Text("Read aloud"))
            }
            if more { Text("There's more to see in this chat on your iPhone.").font(.caption2).foregroundStyle(.secondary) }
        }
    }
}

/// What the bot asks before it goes on. One answer goes, from a tap.
struct WatchGuestPrompt: View {
    @ObservedObject var model: GuestChatModel
    let prompt: GuestTranscript.Prompt
    @State private var answering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(model.bot.name) needs your OK").font(.footnote.weight(.semibold)).foregroundStyle(Color.watchAttention)
            Text(verbatim: prompt.text).font(.caption)
            if prompt.kind == "approval" {
                if prompt.choices.contains("once") { choice("Allow once", "once") }
                if GuestChatModel.offersAlways(prompt) { choice("Always allow", "always") }
                if prompt.choices.contains("deny") { choice("Deny", "deny", role: .destructive) }
            } else {
                Text("Answer this in the chat on your iPhone.").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(WatchCard())
    }

    private func choice(_ title: LocalizedStringKey, _ value: String, role: ButtonRole? = nil) -> some View {
        Button(title, role: role) {
            guard !answering else { return }
            answering = true
            Task {
                await model.answer(prompt: prompt.id, choice: value)
                answering = false
            }
        }
        .disabled(answering)
        // Two can wait at once: each says what it's for.
        .accessibilityLabel(Text(title) + Text(verbatim: ", " + prompt.text))
    }
}

/// Reads one reply with the Watch's own voice. Never over a call.
@MainActor
final class WatchGuestReader: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var reading: String?
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func toggle(_ text: String, id: String) {
        let again = reading == id
        stop()
        guard !again, !WatchGuestLiveCall.isAnyOn, !WatchVoiceCall.shared.isActive, !HermesWatchCalls.shared.holdsCall else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
            try session.setActive(true)
        } catch { return }
        let utterance = AVSpeechUtterance(string: text)
        current = utterance
        reading = id
        synthesizer.speak(utterance)
    }

    func stop() {
        guard reading != nil else { return }
        current = nil
        reading = nil
        synthesizer.stopSpeaking(at: .immediate)
        release()
    }

    private func release() {
        // A call that started meanwhile has the session now.
        guard !WatchGuestLiveCall.isAnyOn, !WatchVoiceCall.shared.isActive, !HermesWatchCalls.shared.holdsCall else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let done = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let current = self.current, ObjectIdentifier(current) == done else { return }
            self.current = nil
            self.reading = nil
            self.release()
        }
    }
}
