//
//  WatchHomeView.swift
//  Conduit Watch
//
//  The home screen: the V2 voice button to talk to Hermes, or with
//  several bots on the iPhone's dashboard a short list of their faces to
//  call (Eric, 2026-11-29); the voice it will use, and settings.
//

import SwiftUI

struct WatchHomeView: View {
    @EnvironmentObject private var call: WatchVoiceCall
    @EnvironmentObject private var link: WatchLink
    @Environment(\.watchAccent) private var accent

    /// The iPhone found this voice can't start for its Hermes profile.
    private var notSetUp: Bool {
        link.phoneContext?.notSetUp(call.engine.callVoice) == true
    }

    var body: some View {
        WatchHomeList(guests: link.guests) { ownHermes }
            .navigationTitle("Conduit")
            .watchBackdrop()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        WatchSettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel(Text("Settings"))
                }
            }
    }

    /// Calls to the wearer's own Hermes. None with guest access only: there's no Hermes of theirs to call.
    @ViewBuilder
    private var ownHermes: some View {
        if !link.guests.guestOnly {
            VStack(spacing: 10) {
                if let agents = link.phoneContext?.agents, agents.count > 1 {
                    agentList(agents)
                } else {
                    startButton
                    Text("Talk to Hermes")
                        .font(.headline)
                }
                NavigationLink {
                    WatchEnginePicker()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: call.engine.symbol)
                            .foregroundStyle(accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(call.engine.title)
                                .font(.footnote.weight(.semibold))
                            WatchEngineDetail(engine: call.engine, notSetUp: notSetUp)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(WatchCard())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Voice: \(call.engine.title)"))
                .accessibilityValue(notSetUp ? Text("Not set up on your Hermes host") : Text(call.engine.detail))
                if WatchVoiceCall.callsWork { chatRow }
                // Calls from Hermes ring the Watch only while its voice can
                // start (WatchCallVoices). Its keys and sign-in are on the
                // iPhone's Voice page, whatever the voice.
                if !WatchVoiceCall.callsWork {
                    // #1346: say so before a call, not after it fails.
                    oldWatchOSNote
                        .font(.caption2)
                        .foregroundStyle(Color.watchAttention)
                        .multilineTextAlignment(.center)
                } else if notSetUp, HermesWatchCalls.ringingBuilt, link.phoneContext?.callsRing == true {
                    Text("Calls from Hermes ring only your iPhone until \(call.engine.title) is set up. Voice settings in Conduit on your iPhone show what it needs.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    /// Whether the next call continues the bot's Bot Chat or starts clean.
    private var chatRow: some View {
        NavigationLink {
            WatchCallChatPicker()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: call.chat.symbol)
                    .foregroundStyle(accent)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.chat.title)
                        .font(.footnote.weight(.semibold))
                    Text(call.chat.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(WatchCard())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Chat: \(call.chat.title)"))
        .accessibilityValue(Text(call.chat.detail))
    }

    /// The iPhone rings for calls from Hermes only where they ring at all.
    private var oldWatchOSNote: Text {
        if HermesWatchCalls.ringingBuilt, link.phoneContext?.callsRing == true {
            return Text("Calls from the Watch don't work on watchOS 10. Talk to Hermes in Conduit on your iPhone, which rings for calls from Hermes too.")
        }
        return Text("Calls from the Watch don't work on watchOS 10. Talk to Hermes in Conduit on your iPhone.")
    }

    /// The bots to call, the hands-free profile's first: a tap calls
    /// that bot, and double tap calls the first.
    private func agentList(_ agents: [WatchPhoneContext.WatchAgent]) -> some View {
        VStack(spacing: 6) {
            ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                let row = Button {
                    call.start(agent: agent)
                } label: {
                    HStack(spacing: 10) {
                        WatchAgentPicture(agent: agent, size: index == 0 ? 40 : 34)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: agent.name)
                                .font(index == 0 ? .headline : .body.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            // Another combined dashboard's bot: its dashboard.
                            if let place = agent.place {
                                Text(verbatim: place)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "phone.fill")
                            .font(.footnote)
                            .foregroundStyle(accent)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(WatchCard())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(agent.place.map { Text("Call \(agent.name) on \($0)") } ?? Text("Call \(agent.name)"))
                if index == 0 {
                    if #available(watchOS 11, *) {
                        row.handGestureShortcut(.primaryAction)
                    } else {
                        row
                    }
                } else {
                    row
                }
            }
        }
    }

    @ViewBuilder
    private var startButton: some View {
        let button = Button {
            call.start()
        } label: {
            WatchVoiceButtonFace(size: 80)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Start a call"))
        if #available(watchOS 11, *) {
            // Double tap starts a call too.
            button.handGestureShortcut(.primaryAction)
        } else {
            button
        }
    }
}

/// Home's scroll: the wearer's own Hermes, then the bots shared with them.
private struct WatchHomeList<Own: View>: View {
    @ObservedObject var guests: WatchGuests
    @ViewBuilder let own: Own

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                own
                if guests.locked || !guests.offers.isEmpty || !guests.joined.isEmpty {
                    WatchGuestSection(guests: guests)
                }
            }
            .padding(.horizontal, 4)
        }
        .alert(guests.ended.map { String(localized: "\($0.name)'s bots are no longer shared with this Watch.") } ?? "",
               isPresented: Binding(get: { guests.ended != nil }, set: { if !$0 { guests.ended = nil } })) {}
    }
}

/// A voice's line under its name: where it runs, or that the iPhone found
/// it can't start.
struct WatchEngineDetail: View {
    let engine: WatchVoiceEngine
    let notSetUp: Bool

    var body: some View {
        if notSetUp {
            Text("Not set up on your Hermes host")
                .font(.caption2)
                .foregroundStyle(Color.watchAttention)
        } else {
            Text(engine.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

/// Picks the voice the next call talks to.
struct WatchEnginePicker: View {
    @EnvironmentObject private var call: WatchVoiceCall
    @EnvironmentObject private var link: WatchLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.watchAccent) private var accent

    var body: some View {
        List {
            ForEach(WatchVoiceEngine.allCases) { engine in
                Button {
                    call.engine = engine
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: engine.symbol)
                            .foregroundStyle(accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.title)
                            WatchEngineDetail(engine: engine, notSetUp: link.phoneContext?.notSetUp(engine.callVoice) == true)
                        }
                        Spacer(minLength: 0)
                        if engine == call.engine {
                            Image(systemName: "checkmark")
                                .foregroundStyle(accent)
                        }
                    }
                }
                .accessibilityAddTraits(engine == call.engine ? .isSelected : [])
            }
            Section {
                Text("Your iPhone sets up each call with your Hermes profile's memory, persona and voice settings. Calls are saved to your iPhone's voice history.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .navigationTitle("Voice")
        .watchBackdrop()
    }
}

/// Picks the chat the next calls go into.
struct WatchCallChatPicker: View {
    @EnvironmentObject private var call: WatchVoiceCall
    @Environment(\.dismiss) private var dismiss
    @Environment(\.watchAccent) private var accent

    var body: some View {
        List {
            ForEach(WatchCallChat.allCases) { chat in
                Button {
                    call.chat = chat
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: chat.symbol)
                            .foregroundStyle(accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chat.title)
                            Text(chat.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if chat == call.chat {
                            Image(systemName: "checkmark")
                                .foregroundStyle(accent)
                        }
                    }
                }
                .accessibilityAddTraits(chat == call.chat ? .isSelected : [])
            }
            Section {
                Text("A fresh chat keeps the same bot, tools and memory, but not what was said in its Bot Chat, so quick calls use fewer tokens. Calls from Hermes aren't affected.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .navigationTitle("Chat")
        .watchBackdrop()
    }
}

/// Settings and the call log.
struct WatchSettingsView: View {
    @EnvironmentObject private var link: WatchLink
    @EnvironmentObject private var call: WatchVoiceCall
    @Environment(\.watchAccent) private var accent

    var body: some View {
        List {
            // Watch calls don't work on watchOS 10 (#1346): nothing to start.
            if WatchVoiceCall.callsWork {
                Section {
                    Toggle("Call on open", isOn: $call.startsOnOpen)
                        .tint(accent)
                } footer: {
                    Text("Opening Conduit starts a call right away. A tapped notification starts no call, unless it's a call from Hermes. Turn this off to start each call with a tap. On your watch face, Talk to Hermes always starts a call, and Open Conduit never does.")
                }
            }
            Section {
                NavigationLink {
                    WatchEnginePicker()
                } label: {
                    Label("Voice", systemImage: "waveform")
                }
                if WatchVoiceCall.callsWork {
                    NavigationLink {
                        WatchCallChatPicker()
                    } label: {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right")
                    }
                }
                NavigationLink {
                    WatchLogView()
                } label: {
                    Label("Call log", systemImage: "list.bullet.rectangle")
                }
            }
            Section {
                Label {
                    Text(link.isReachable ? String(localized: "iPhone connected") : String(localized: "iPhone not connected right now"))
                } icon: {
                    Image(systemName: link.isReachable ? "iphone" : "iphone.slash")
                }
                .font(.footnote)
                .foregroundStyle(link.isReachable ? .primary : .secondary)
            } footer: {
                Text("Calls need Conduit on your iPhone to start. Once a call is on, it carries on with your wrist down and your iPhone locked.")
            }
            // As the padlock or shield on the iPhone's dashboard row.
            if let encryption = link.phoneContext?.encryption {
                Section {
                    Label {
                        Text(encryption == .quantumSafe ? String(localized: "Notifications quantum-safe") : String(localized: "Notifications encrypted"))
                    } icon: {
                        Image(systemName: encryption == .quantumSafe ? "lock.shield.fill" : "lock.fill")
                            .foregroundStyle(accent)
                    }
                    .font(.footnote)
                } footer: {
                    Text(encryption == .quantumSafe
                        ? String(localized: "Your active dashboard's notifications are end-to-end encrypted and quantum-safe: the relay sees when they arrive, not what they say. Conduit on your iPhone has the details.")
                        : String(localized: "Your active dashboard's notifications are end-to-end encrypted: the relay sees when they arrive, not what they say. Conduit on your iPhone has the details."))
                }
            }
            if let version {
                Section {
                    Text("Version \(version)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }
        }
        .navigationTitle("Settings")
        .watchBackdrop()
    }

    private var version: String? {
        let info = Bundle.main.infoDictionary
        guard let short = info?["CFBundleShortVersionString"] as? String else { return nil }
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }
}

/// The Watch's side of the call log, newest first. The iPhone keeps the
/// whole log, Watch lines included, to share from Settings > CarPlay & Watch.
struct WatchLogView: View {
    @ObservedObject private var log = WatchCallLog.shared
    @State private var confirmingClear = false

    /// Newest first, each line keyed by its running number.
    private var numberedLines: [(number: Int, text: String)] {
        let first = log.firstLineNumber
        return log.lines.enumerated().reversed().map { (number: first + $0.offset, text: $0.element) }
    }

    var body: some View {
        List {
            Section {
                Text("Every call's log also reaches your iPhone, where Settings > CarPlay & Watch > Apple Watch can share it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
            Button(role: .destructive) {
                confirmingClear = true
            } label: {
                Text("Clear")
            }
            ForEach(numberedLines, id: \.number) { line in
                Text(verbatim: line.text)
                    .font(.caption2.monospaced())
            }
        }
        .navigationTitle("Call log")
        .watchBackdrop()
        .confirmationDialog("Clear the Watch call log?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) { log.clear() }
        }
    }
}
