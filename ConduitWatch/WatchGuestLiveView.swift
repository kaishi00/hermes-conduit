//
//  WatchGuestLiveView.swift
//  Conduit Watch
//
//  A guest's Live call with a shared bot (WatchGuestLiveCall): consent
//  before every call, the call's controls, and what it put in the chat.
//

import SwiftUI
import WatchKit

struct WatchGuestLiveView: View {
    @ObservedObject var guests: WatchGuests
    @StateObject private var model: GuestChatModel
    @StateObject private var call = WatchGuestLiveCall(line: { WatchBridgeSocket(url: $0.url, watchKey: $0.watchKey) },
                                                       sound: { WatchGuestCallSound() })
    @Environment(\.watchAccent) private var accent

    init(guests: WatchGuests, session: GuestSession, bot: GuestBot) {
        self.guests = guests
        // A chat of its own, as a call on the iPhone gets.
        _model = StateObject(wrappedValue: GuestChatModel(session: session, bot: bot, chat: nil, classic: true))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                status
                controls
                // A finished request moves from the turns to the chat's saved messages.
                ForEach(shownMessages) { message in
                    Text(verbatim: message.text).font(.caption).foregroundStyle(message.role == "user" ? .secondary : .primary)
                }
                ForEach(shownTurns) { turn in
                    if model.drawsWords(turn, with: shownMessages) {
                        Text(verbatim: turn.text).font(.caption).foregroundStyle(.secondary)
                    }
                    reply(turn)
                    if let prompt = model.openPrompt(turn.id) { WatchGuestPrompt(model: model, prompt: prompt).id(prompt.id) }
                }
                if let notice = model.notice { Text(verbatim: notice).font(.caption2).foregroundStyle(Color.watchAttention) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(Text(verbatim: model.bot.name))
        .watchBackdrop()
        .animation(.snappy, value: call.phase)
        .task {
            while !Task.isCancelled {
                await model.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear { call.end() }
        .confirmationDialog(Text(verbatim: model.retryAsk?.question ?? ""), isPresented: Binding(
            get: { model.retryAsk != nil }, set: { if !$0 { model.retryAsk = nil } }), titleVisibility: .visible, presenting: model.retryAsk) { ask in
            Button("Retry") { Task { await model.confirmRetry(ask.turn) } }
        }
    }

    @ViewBuilder private func reply(_ turn: GuestChatModel.Turn) -> some View {
        switch model.reply(turn.id) {
        case .takingAMoment:
            Text(verbatim: GuestChatModel.takingAMoment(bot: model.bot.name)).font(.caption2).foregroundStyle(.secondary)
        case .arriving(let text):
            if text.isEmpty { ProgressView() } else { Text(verbatim: text).font(.caption) }
        case .checking(let text, let again):
            if !text.isEmpty { Text(verbatim: text).font(.caption) }
            Text("Checking on this reply…").font(.caption2).foregroundStyle(.secondary)
            if again { Button("Check again") { model.checkAgain(turn.id) } }
        case .done(let text, _, _):
            if !text.isEmpty { Text(verbatim: text).font(.caption) }
        case .didntFinish(let text, let tools):
            if !text.isEmpty { Text(verbatim: text).font(.caption) }
            Text(verbatim: ([GuestChatModel.didntFinish] + tools).joined(separator: "\n")).font(.caption2).foregroundStyle(Color.watchAttention)
            retry(turn)
        case .refused(let words):
            Text(verbatim: words).font(.caption2).foregroundStyle(Color.watchAttention)
        case .notSent:
            Text(verbatim: GuestChatModel.notSent).font(.caption2).foregroundStyle(Color.watchAttention)
            retry(turn)
        }
    }

    /// As in the chat (WatchGuestChatView): sent again only by a tap, and asked first when tools ran.
    @ViewBuilder private func retry(_ turn: GuestChatModel.Turn) -> some View {
        if !turn.retried {
            Button("Retry") { Task { await model.retry(turn.id) } }
                .disabled(model.sending || model.runningTurn != nil || model.closed)
        }
    }

    private var shownMessages: [GuestMessage] { Array(model.messages.suffix(4)) }

    /// The newest, and any earlier one that still runs or waits for a tap.
    private var shownTurns: [GuestChatModel.Turn] {
        let turns = model.turns
        return turns.filter { turn in
            turn.id == turns.last?.id || model.openPrompt(turn.id) != nil
                || model.session.transcripts[turn.id].map { !$0.state.isClosed } ?? false
        }
    }

    @ViewBuilder private var status: some View {
        switch call.phase {
        case .ready:
            consent
        case .connecting:
            HStack { ProgressView().frame(width: 20, height: 20); Text("Connecting…") }
        case .reconnecting:
            HStack { ProgressView().frame(width: 20, height: 20); Text("Reconnecting…") }
        case .on:
            onCall(String(localized: "On a Live call"), "waveform")
        case .standby:
            onCall(String(localized: "On standby. Say something to go on."), "pause.circle")
        case .over(let reason):
            Text(verbatim: Self.overText(reason, sent: call.sent))
            consent
        }
    }

    private func onCall(_ words: String, _ symbol: String) -> some View {
        Button { call.tap() } label: {
            Label {
                Text(verbatim: call.soundPaused ? String(localized: "Tap to use the microphone again")
                    : call.muted ? words + " · " + String(localized: "Muted") : words)
            } icon: {
                Image(systemName: call.soundPaused ? "speaker.slash" : call.muted ? "mic.slash" : symbol).foregroundStyle(accent)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(call.soundPaused ? Text(verbatim: "") : Text("Stops what the voice is saying"))
    }

    private var consent: some View {
        Text(verbatim: String(localized: "Live call: OpenAI hears you and speaks, on your host's OpenAI account. What you ask \(model.bot.name) goes into this chat, which your host can read. Choose Call if you agree."))
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var controls: some View {
        if call.isOn {
            Button(call.muted ? String(localized: "Unmute") : String(localized: "Mute")) { call.mute(!call.muted) }
            Button("End call", role: .destructive) { call.end() }
        } else {
            Button("Call") { start() }
        }
        // A request can still run once the call is over.
        if model.runningTurn != nil { Button("Stop") { Task { await model.stop() } } }
    }

    private func start() {
        let owner = model.session.access.ownerInbox
        let bot = model.bot.name
        call.start(model, holding: { [weak guests] on in guests?.hold(owner, on) },
                   mayStart: { !WatchVoiceCall.shared.isActive && !HermesWatchCalls.shared.holdsCall },
                   attention: { needsOK in
                       WKInterfaceDevice.current().play(.notification)
                       AccessibilityNotification.Announcement(needsOK ? String(localized: "\(bot) needs your OK")
                           : String(localized: "Answer this in the chat on your iPhone.")).post()
                   })
    }

    /// As on the iPhone (GuestLiveCall.overText).
    static func overText(_ reason: String, sent: Bool) -> String {
        switch reason {
        case "other_call", "busy":
            return String(localized: "There's already a call on. End it, then call again.")
        case "no_microphone":
            return String(localized: "Conduit can't use the microphone. Allow it for Conduit in Settings, then try again.")
        case "live_off":
            return String(localized: "Live calls are off for this bot.")
        case "live_limit":
            return String(localized: "This bot has no more Live calls today. Its host's settings limit them.")
        case "not_yours", "revoked", "stale_bot", "access_changed":
            return String(localized: "The call ended because your access to this bot changed.")
        case "audio_format":
            return String(localized: "Hermes sends GPT-Live's audio in a format this Watch build can't play. Update Conduit and the conduit_push plugin together.")
        case "live_failed", "unreachable", "unavailable", "no_sound":
            return String(localized: "The call couldn't start. Try again in a moment.")
        default:
            return sent ? String(localized: "The call ended. What you asked is in the chat.")
                : String(localized: "The call ended.")
        }
    }
}
