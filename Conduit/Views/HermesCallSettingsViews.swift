//
//  HermesCallSettingsViews.swift
//  Conduit
//
//  Settings › Calls from Hermes (#449): whether Hermes may call, whether
//  "call me when it's done" works, whether Hermes may decide to call and
//  call about approvals and questions (plugin 0.14+), the user's note on
//  what's worth such a call (plugin 0.16+), the profile's limits, a test
//  call and how to use calls. The settings live with the notifier plugin
//  on the Hermes host, per profile.
//  Design: /mnt/project-files/designs/hermes-calls-teaching.md
//

import Combine
import Contacts
import ContactsUI
import SwiftUI

/// What Settings needs to show the profile's call settings.
struct HermesCallSettingsModel {
    var profile: String
    /// The server the settings are on; with the profile, whose they are.
    var dashboardID: UUID?
    /// The profile's bot as Conduit shows it, the name its contact gets.
    var botName: String = HermesCallerName.fallback
    /// Nil until read from the host.
    var status: HermesCallsStatus?
    /// Reads them again; false when the host couldn't answer.
    var load: () async -> Bool
    /// The settings last read from the host, as they are now.
    var current: @MainActor () -> HermesCallSettings?
    /// Saves every setting; false when the host didn't take them.
    var save: (HermesCallSettings) async -> Bool
    /// This iPhone's saved places (Settings > Location), for "Don't call me
    /// while I'm at"; their ids are what the host keeps.
    var places: [LocationSavedPlace] = []

    /// Whose settings these are: the server and the profile.
    var owner: String { "\(dashboardID?.uuidString ?? "")|\(profile)" }
}

/// Formats for the call settings, in the app's language.
enum HermesCallSettingsFormat {
    /// The spacing choices offered, inside the host's bounds, with the
    /// current one kept even when it isn't a usual step.
    static func gapChoices(bounds: ClosedRange<Int>, current: Int) -> [Int] {
        let steps = [30, 60, 120, 300, 600, 1_800, 3_600].filter(bounds.contains)
        return Array(Set(steps + [current])).sorted()
    }

    /// "2 minutes", "1 hour, 30 minutes".
    static func gap(seconds: Int, locale: Locale = AppLocalization.formattingLocale) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute, .second]
        return formatter.string(from: TimeInterval(seconds)) ?? "\(seconds)"
    }

    /// What the test call sends, in the app's language.
    static var testCallPrompt: String { AppLocalization.string("Call me now to test calls.", table: .voice) }

    /// What Have Hermes watch for this sends: scheduled checks for what the
    /// call note describes, brought in line with an edited note rather
    /// than added again (plugin 0.16.2's call watches). The note goes as
    /// typed (saved or not), trimmed the way the host keeps it.
    static func watchPrompt(_ note: String) -> String {
        AppLocalization.string("Make my scheduled checks that call me match this note. Update the ones I already have instead of adding new ones:\n\(rules(note))", table: .voice)
    }

    /// The note as the host keeps it: each line trimmed, no empty lines.
    static func rules(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// The host counts characters as Unicode scalars (Python), so a note
    /// is held to its limit in those, not in what Swift counts. Whole
    /// characters only: cut inside one (a family emoji, a flag), half of it
    /// would stay.
    static func limitRules(_ text: String, to max: Int) -> String? {
        guard text.unicodeScalars.count > max else { return nil }
        var kept = ""
        var count = 0
        for character in text {
            let scalars = character.unicodeScalars.count
            guard count + scalars <= max else { break }
            kept.append(character)
            count += scalars
        }
        return kept
    }
}

/// Settings › Calls from Hermes.
struct HermesCallsSettingsPage: View {
    let model: HermesCallSettingsModel
    /// Whether the host hears about calls the user declined or missed.
    let hearsMissedCalls: Bool
    let startTestCall: () -> Void
    /// Opens a chat asking Hermes to watch for what the note describes.
    let startWatch: (String) -> Void
    /// The host rings a test call itself (plugin 0.239+): Test a call
    /// replaces the chat Try a test call opened.
    var ringsTestCall = false
    @ObservedObject var appLanguage = AppLanguageStore.shared

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            if ringsTestCall {
                HermesTestCallSection(profile: model.profile)
                    // A pending ring answers to the section that asked.
                    .id(model.owner)
            }
            HermesCallSettingsSection(model: model, startTestCall: ringsTestCall ? nil : startTestCall, startWatch: startWatch)
                // Another profile's or server's settings start their own
                // draft rather than take this one's (issue 1974).
                .id(model.owner)
            HermesCallsHowToSection(settings: model.status?.settings, hearsMissedCalls: hearsMissedCalls)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

/// What to say to get a call, and what else to know.
struct HermesCallsHowToSection: View {
    /// The host's settings, which say what it can do; nil until read.
    let settings: HermesCallSettings?
    let hearsMissedCalls: Bool

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("How to use calls", table: .voice), symbol: "text.bubble", tint: .conduitAccent) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Ask in any chat or voice call: “Call me when the tests finish.” Your iPhone rings once the job is done, and answering opens voice in that chat.", systemImage: "phone.arrow.down.left")
                if settings?.decides != nil {
                    Label("To be called when something happens, ask Hermes to watch for it: “Check my homelab every 5 minutes and call me if it's down for more than 10 minutes.” Hermes sets up a scheduled check that calls you.", systemImage: "binoculars")
                }
                if settings?.rules != nil {
                    Label("To let Hermes call on its own, turn on Hermes decides when to call and write what's worth a call. Hermes checks your note before each call it decides to make.", systemImage: "sparkles")
                } else if settings?.decides != nil {
                    Label("To let Hermes call on its own when news can't wait, turn on Hermes decides when to call.", systemImage: "sparkles")
                }
                if hearsMissedCalls {
                    Label("If you decline or miss a call, Hermes knows the next time you write in that chat.", systemImage: "phone.down")
                }
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// The system's new-contact screen, filled in with the address Hermes
/// calls ring from. It runs outside Conduit's process, so it needs no
/// contacts permission.
struct HermesNewContactSheet: UIViewControllerRepresentable {
    let profile: String
    let name: String
    @Environment(\.dismiss) private var dismiss

    /// The bot, at the address its calls ring from: its name is what the
    /// call screen shows once the contact is saved.
    static func contact(profile: String, name: String) -> CNMutableContact {
        let contact = CNMutableContact()
        contact.givenName = name
        contact.emailAddresses = [CNLabeledValue(label: CNLabelOther, value: HermesCallerName.contactAddress(profile: profile) as NSString)]
        return contact
    }

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: { dismiss() }) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = CNContactViewController(forNewContact: Self.contact(profile: profile, name: name))
        controller.delegate = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        let dismiss: () -> Void

        init(dismiss: @escaping () -> Void) {
            self.dismiss = dismiss
        }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            dismiss()
        }
    }
}

struct HermesCallSettingsSection: View {
    let model: HermesCallSettingsModel
    var startTestCall: (() -> Void)?
    var startWatch: ((String) -> Void)?
    @State private var draft: HermesCallSettings
    /// The note as typed; saved when the field lets go of the keyboard.
    @State private var rulesText: String
    @FocusState private var rulesFocused: Bool
    /// This iPhone's own setting, not the host's.
    @AppStorage(HermesNativeCalls.ringsKey) private var ringsLikeCall = true
    @ObservedObject private var notifications = PushNotificationService.shared
    @State private var loadFailed = false
    @State private var addsContact = false
    /// The plugin pairs a profile with several devices (issue 2758), read
    /// as the plugin's status changes, so the Watch caption follows an
    /// update landing while the page is open.
    @State private var pluginPairsEveryDevice: Bool
    /// Built once with the view, so `.onReceive` doesn't subscribe again on
    /// each render (issue 2778).
    @State private var pairsEveryDeviceChanges: AnyPublisher<Bool, Never>
    /// This iPhone's ringtones (issue 2445): every bot's, and this bot's
    /// own when it has one.
    @State private var ringtoneForAll: HermesRingtone
    @State private var ringtoneOwn: HermesRingtone?
    @State private var ringtonePreview = HermesRingtonePreview()
    /// This bot's "Answer automatically" on this iPhone (issue 3421).
    @State private var autoAnswer: HermesAutoAnswer
    /// "Start on the speaker", every bot's on this iPhone.
    @State private var startsOnSpeaker = HermesCallSpeakerStart().isOn
    @State private var saveTask: Task<Void, Never>?
    /// Whose settings the draft holds, and how they're saved: a switch of
    /// profile or server can hand this view another's model before it
    /// goes, and the draft still saves to its own (issue 1974).
    @State private var draftOwner: String
    @State private var draftSave: (HermesCallSettings) async -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: HermesCallSettingsModel, startTestCall: (() -> Void)? = nil, startWatch: ((String) -> Void)? = nil) {
        self.model = model
        self.startTestCall = startTestCall
        self.startWatch = startWatch
        let settings = model.status?.settings ?? HermesCallSettings()
        _draft = State(initialValue: settings)
        _rulesText = State(initialValue: settings.rules ?? "")
        _draftOwner = State(initialValue: model.owner)
        _draftSave = State(initialValue: model.save)
        let ringtones = HermesRingtoneStore()
        _ringtoneForAll = State(initialValue: ringtones.forAll)
        _ringtoneOwn = State(initialValue: ringtones.own(profile: model.profile))
        _autoAnswer = State(initialValue: HermesAutoAnswerStore().choice(profile: model.profile))
        _pluginPairsEveryDevice = State(initialValue: Self.pairsEveryDevice)
        _pairsEveryDeviceChanges = State(initialValue: Self.makePairsEveryDeviceChanges())
    }

    /// Whether the model shown is the draft's own.
    private var modelOwnsDraft: Bool { model.owner == draftOwner }

    /// Saved once the user stops tapping, so a stepper run is one save.
    /// Saves go one at a time, so the newest change lands last; one the host
    /// didn't take puts back what it holds. Animated, so the rows a toggle
    /// reveals slide in rather than pop.
    private func change(_ edit: (inout HermesCallSettings) -> Void) {
        let animation = ConduitMotion.ease(reduceMotion: reduceMotion)
        withAnimation(animation) { edit(&draft) }
        let previous = saveTask
        previous?.cancel()
        let settings = draft
        // Another's model has no say over this draft: it saves to its own.
        let ownModel = modelOwnsDraft
        let save = ownModel ? model.save : draftSave
        let current = model.current
        let editTimeSettings = ownModel ? model.status?.settings : nil
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            await previous?.value
            guard !Task.isCancelled else { return }
            let saved = await save(settings)
            guard !Task.isCancelled else { return }
            saveTask = nil
            // What the host holds now, including saves since this edit.
            if !saved, ownModel, let hostSettings = current() ?? editTimeSettings {
                withAnimation(animation) { draft = hostSettings }
            }
        }
    }

    /// Saves the note if it changed. Calls you ask for don't read it.
    private func commitRules() {
        guard draft.rules != nil else { return }
        let rules = HermesCallSettingsFormat.rules(rulesText)
        guard rules != draft.rules else { return }
        change { $0.rules = rules }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<HermesCallSettings, Value>) -> Binding<Value> {
        Binding(
            get: { draft[keyPath: keyPath] },
            set: { value in change { $0[keyPath: keyPath] = value } }
        )
    }

    /// A setting only newer hosts have: shown only when the host has it.
    private func optionalBinding(_ keyPath: WritableKeyPath<HermesCallSettings, Bool?>) -> Binding<Bool> {
        Binding(
            get: { draft[keyPath: keyPath] ?? false },
            set: { value in change { $0[keyPath: keyPath] = value } }
        )
    }

    /// A Focus lets a call through only from its allowed people, matched
    /// by contact, so each bot needs its own contact to be allowed in one
    /// (#1606, Eric chose one contact per bot).
    private var focusContactRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                addsContact = true
            } label: {
                Label(AppLocalization.string("Add \(model.botName) to Contacts", table: .voice), systemImage: "person.crop.circle.badge.plus")
            }
            .accessibilityIdentifier("hermesCalls.addContact")
            Text("A Focus or Do Not Disturb silences Hermes' calls. To let them ring through one, save this contact once, then add it to that Focus's People in Settings > Focus. Other callers still follow the Focus's settings.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $addsContact) {
            HermesNewContactSheet(profile: model.profile, name: model.botName)
                .ignoresSafeArea()
        }
    }

    /// A pick plays once, so the user hears it without placing a call.
    private func previewRingtone(_ ringtone: HermesRingtone) {
        let appState = AppStateRuntimeRegistry.shared.existing
        // A call from Hermes ringing or answered counts too, before its
        // voice has started. The preview itself stays quiet on a phone call
        // of another app's.
        ringtonePreview.play(ringtone, voiceInUse: appState.map { $0.isVoiceInUse || $0.isCallHoldingAudio || $0.isWatchVoiceCallActive } ?? false)
    }

    /// This bot's own ringtone: none of its own, or any of the tones.
    private var ownRingtoneChoices: [(id: HermesRingtone?, title: String)] {
        var choices: [(id: HermesRingtone?, title: String)] = [(id: nil, title: AppLocalization.string("Same as other bots", table: .voice))]
        for ringtone in HermesRingtone.allCases {
            choices.append((id: ringtone, title: ringtone.title))
        }
        return choices
    }

    /// The ringtone for every bot, and this bot's own (issue 2445). Kept on
    /// this iPhone, which shares it with the Watch: CallKit rings with a
    /// sound from the app's own bundle.
    @ViewBuilder
    private var ringtoneRows: some View {
        ConduitMenuPicker(
            value: ringtoneForAll,
            choices: HermesRingtone.allCases.map { (id: $0, title: $0.title) },
            onSelect: { ringtone in
                ringtoneForAll = ringtone
                HermesRingtoneStore().forAll = ringtone
                AppStateRuntimeRegistry.shared.existing?.shareWatchCallVoices()
                previewRingtone(ringtone)
            }
        ) {
            Text(AppLocalization.string("Ringtone", table: .voice)).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("hermesCalls.ringtone")
        SettingsRowScopeLine("Ringtone", in: "Calls from Hermes")
        // A call that names no profile has no bot to give its own.
        if HermesRingtoneStore.bot(model.profile) != nil {
            ConduitMenuPicker(
                value: ringtoneOwn,
                choices: ownRingtoneChoices,
                onSelect: { ringtone in
                    ringtoneOwn = ringtone
                    HermesRingtoneStore().setOwn(ringtone, profile: model.profile)
                    AppStateRuntimeRegistry.shared.existing?.shareWatchCallVoices()
                    previewRingtone(ringtone ?? ringtoneForAll)
                }
            ) {
                Text(AppLocalization.string("Ringtone for \(model.botName)", table: .voice)).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("hermesCalls.ringtoneOwn")
            SettingsScopeLine(.profileOnDevice)
        }
        Text(AppLocalization.string("Each bot can ring with its own tone. iOS shares only its default ringtone with apps, so the others are Conduit's own.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
    }

    /// "Answer automatically" (issue 3421): this bot's calls connect on
    /// their own after a short wait, on this iPhone only.
    @ViewBuilder
    private var autoAnswerRow: some View {
        ConduitMenuPicker(
            value: autoAnswer,
            choices: HermesAutoAnswer.allCases.map { (id: $0, title: $0.title) },
            onSelect: { choice in
                autoAnswer = choice
                HermesAutoAnswerStore().set(choice, profile: model.profile)
            }
        ) {
            Text(AppLocalization.string("Answer automatically", table: .voice)).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("hermesCalls.autoAnswer")
        Text(AppLocalization.string("Calls from \(model.botName) connect on their own after the wait, on the speaker unless headphones or a car are connected. Decline while it rings to stop it. A call never answers while you're on another call, or when a Focus silences it.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        SettingsRowScopeLine("Answer automatically", in: "Calls from Hermes")
    }

    /// "Start on the speaker": an answered call moves off the earpiece
    /// once. Only an iPhone has an earpiece to start on.
    @ViewBuilder
    private var speakerStartRow: some View {
        if VoiceAudioSessionCoordinator.deviceHasEarpiece {
            Toggle(AppLocalization.string("Start on the speaker", table: .voice), isOn: Binding(
                get: { startsOnSpeaker },
                set: { on in
                    startsOnSpeaker = on
                    HermesCallSpeakerStart().isOn = on
                }
            ))
            .accessibilityIdentifier("hermesCalls.startsOnSpeaker")
            Text(AppLocalization.string("A call you answer starts on the speaker instead of the earpiece, unless headphones or a car are connected. Calls you start in Conduit already use the speaker. For every bot, on this iPhone.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            SettingsRowScopeLine("Start on the speaker", in: "Calls from Hermes")
        }
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Calls from Hermes"), symbol: "phone.arrow.down.left", tint: .green) {
            if let status = model.status {
                Toggle("Hermes can call me", isOn: binding(\.enabled))
                    .disabled(!status.paired)
                Text("When a job you asked about is done, Hermes calls you so you can talk it through. Your iPhone rings like a phone call; where it can't, a “Hermes wants to talk” notification comes instead: tap Talk to answer.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if !status.paired {
                    Text("Turn on notifications for this profile first, in Settings under Notifications: Hermes calls you through them.")
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                }
                if draft.enabled {
                    if HermesNativeCalls.offersRinging {
                        // Animated, so the ringtone and contact rows it
                        // reveals slide in rather than pop.
                        Toggle("Ring like a phone call", isOn: Binding(
                            get: { ringsLikeCall },
                            set: { rings in withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { ringsLikeCall = rings } }
                        ))
                            .onChange(of: ringsLikeCall) { _, _ in HermesNativeCalls.shared.ringingSettingChanged() }
                        Text("On this iPhone and your Apple Watch. Off, a “Hermes wants to talk” notification comes instead: tap Talk to answer.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                        SettingsRowScopeLine("Ring like a phone call", in: "Calls from Hermes")
                        if ringsLikeCall, notifications.watchRingsForAnotherIPhone {
                            // With a pairing per device (issue 2758) pairing adds this
                            // iPhone; removing the other one moves the Watch's ring.
                            Label(pluginPairsEveryDevice
                                  ? AppLocalization.string("Your Apple Watch rings for Conduit on another iPhone, so a call you answer on the Watch goes there. If the Watch is with this iPhone now, remove the other iPhone from each of your profiles in Settings > Notifications to move it here.", table: .voice)
                                  : AppLocalization.string("Your Apple Watch rings for Conduit on another iPhone, so a call you answer on the Watch goes there. If the Watch is with this iPhone now, pair each of your profiles with this iPhone in Settings > Notifications to move it here.", table: .voice),
                                  systemImage: "applewatch.slash")
                                .scaledFont(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("hermesCalls.watchElsewhere")
                        }
                        if ringsLikeCall {
                            ringtoneRows
                            autoAnswerRow
                            speakerStartRow
                            focusContactRow
                        }
                    }
                    Toggle("Call when I ask", isOn: binding(\.whenAsked))
                    Text("Say “call me when it's done” during a live call, or ask Hermes in a chat to call you. Hermes calls about that job once the call has ended; if it finishes while you're still talking, you hear about it in the call instead.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    // The call tool came with plugin 0.14, as did "decides".
                    if let startTestCall, status.paired, draft.whenAsked, draft.decides != nil {
                        testCallRow(startTestCall)
                    }
                    if draft.decides != nil {
                        Toggle("Hermes decides when to call", isOn: optionalBinding(\.decides))
                        Text("Hermes may also call on its own when news can't wait, within your limits. It never calls for routine updates.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if draft.decides == true, draft.rules != nil {
                        rulesField(max: status.rulesMax)
                        // A check's calls are ones the user asked for.
                        if let startWatch, status.paired, draft.whenAsked,
                           !HermesCallSettingsFormat.rules(rulesText).isEmpty {
                            watchRow { startWatch(rulesText) }
                        }
                    }
                    if draft.alerts != nil {
                        Toggle("Call about approvals and questions", isOn: optionalBinding(\.alerts))
                        Group {
                            // The wait is "Wait while I'm at a screen"'s to tell while it's on.
                            if draft.alerts == true, draft.ringNearExpiry == true {
                                if draft.quietAtScreen == true {
                                    Text("Hermes calls when a question has waited for you, shortly before an approval times out, or when a request fails. In a live call you can answer out loud.")
                                } else {
                                    Text("Hermes calls when a question has waited a minute, shortly before an approval times out, or when a request fails. In a live call you can answer out loud.")
                                }
                            } else if draft.alerts == true, draft.quietAtScreen == true {
                                Text("Hermes calls when it has waited for your OK or an answer, or when a request fails. In a live call you can answer out loud.")
                            } else {
                                Text("Hermes calls when it has waited a minute for your OK or an answer, or when a request fails. In a live call you can answer out loud.")
                            }
                        }
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if draft.alerts == true, draft.ringNearExpiry != nil {
                        Toggle("Ring about approvals just before they expire", isOn: optionalBinding(\.ringNearExpiry))
                        Text("An approval nobody has answered calls five minutes before it times out, or after 1 hour 50 minutes if that's sooner, instead of soon after it's raised. With a timeout of six minutes or less, nothing changes.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if draft.alerts == true, draft.quietAtScreen != nil {
                        Toggle("Wait while I'm at a screen", isOn: optionalBinding(\.quietAtScreen))
                        Text("When this is on, Hermes waits longer before calling, up to 10 minutes, while you're talking to it in Hermes Desktop, the dashboard or a terminal, or have the chat open in Conduit, and a failed request there only sends a notification.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ConduitMenuPicker(
                        value: draft.minGapSeconds,
                        choices: HermesCallSettingsFormat.gapChoices(bounds: status.minGapBounds, current: draft.minGapSeconds)
                            .map { (id: $0, title: HermesCallSettingsFormat.gap(seconds: $0)) },
                        onSelect: { seconds in change { $0.minGapSeconds = seconds } }
                    ) {
                        Text("Time between calls").foregroundStyle(.secondary)
                    }
                    Stepper(value: binding(\.perHour), in: status.perHourBounds) {
                        Text(AppLocalization.string("Calls per hour: \(String(draft.perHour))", table: .voice))
                    }
                    Stepper(value: binding(\.perDay), in: status.perDayBounds) {
                        Text(AppLocalization.string("Calls per day: \(String(draft.perDay))", table: .voice))
                    }
                    Text("Past a limit, a finished job sends its usual notification instead of calling. These settings are this profile's, kept on your Hermes host.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    if draft.avoidPlaces != nil || draft.avoidUnknownPlace != nil {
                        avoidPlacesRows
                    }
                }
            } else if loadFailed {
                Text("Couldn't read Hermes' call settings.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Button(AppLocalization.string("Try again")) {
                    Task { await load() }
                }
                .buttonStyle(.settings)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading call settings…")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: model.profile) { await load() }
        .onChange(of: model.status) { _, newValue in
            // The host's answer, unless a change of this view is on its way.
            // (A change still waiting when the view goes is saved anyway:
            // its task outlives the view.)
            guard saveTask == nil, modelOwnsDraft, let settings = newValue?.settings else { return }
            draft = settings
        }
        // The host's note, unless the user is writing one.
        .onChange(of: draft.rules) { _, rules in
            guard !rulesFocused else { return }
            rulesText = rules ?? ""
        }
        .onChange(of: rulesFocused) { _, focused in
            if !focused { commitRules() }
        }
        .onDisappear {
            commitRules()
            ringtonePreview.stop()
        }
        .keyboardDoneButton { rulesFocused = false }
        .onReceive(pairsEveryDeviceChanges) { pluginPairsEveryDevice = $0 }
    }

    private static var pairsEveryDevice: Bool {
        AppStateRuntimeRegistry.shared.existing?.notifierPlugin.reports("pairing-devices") == true
    }

    private static func makePairsEveryDeviceChanges() -> AnyPublisher<Bool, Never> {
        guard let appState = AppStateRuntimeRegistry.shared.existing else { return Empty().eraseToAnyPublisher() }
        return appState.notifierPluginValues.map { $0.reports("pairing-devices") }.removeDuplicates().eraseToAnyPublisher()
    }

    /// "Don't call me while I'm at": the saved places where a call becomes
    /// the usual notification instead; and, on its own, "don't call me when
    /// Conduit can't say where I am" (no recent location, or sharing paused
    /// or off). Each shows only when the host has the setting.
    @ViewBuilder
    private var avoidPlacesRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            if draft.avoidPlaces != nil {
                Text("Don't call me while I'm at")
                    .scaledFont(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if model.places.isEmpty {
                    Text("Save places in Settings under Location first.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.places) { place in
                    Toggle(isOn: avoidBinding(place.id)) {
                        Label {
                            Text(verbatim: place.name)
                        } icon: {
                            Image(systemName: place.kind.symbol)
                        }
                    }
                }
                Text("A call Hermes would make while you're at one of these places comes as the usual “Hermes wants to talk” notification instead. Needs location shared in the background.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if draft.avoidUnknownPlace != nil {
                Toggle("Don't call me when Conduit can't say where I am", isOn: optionalBinding(\.avoidUnknownPlace))
                Text("That's when location sharing is off or paused, or no recent location has been sent. The call comes as the usual notification instead.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func avoidBinding(_ placeID: String) -> Binding<Bool> {
        Binding(
            get: { draft.avoidPlaces?.contains(placeID) ?? false },
            set: { on in
                change { settings in
                    var places = settings.avoidPlaces ?? []
                    places.removeAll { $0 == placeID }
                    if on { places.append(placeID) }
                    settings.avoidPlaces = Array(places.prefix(HermesCallSettings.maxAvoidPlaces))
                }
            }
        )
    }

    private func testCallRow(_ start: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: start) {
                Label(AppLocalization.string("Try a test call", table: .voice), systemImage: "phone.fill")
            }
            .buttonStyle(.settings)
            .accessibilityIdentifier("settings.hermesCallsTest")
            Text(AppLocalization.string("Opens a new chat with “\(HermesCallSettingsFormat.testCallPrompt)” ready to send. Send it, and your iPhone rings when Hermes replies.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func watchRow(_ start: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: start) {
                Label(AppLocalization.string("Have Hermes watch for this", table: .voice), systemImage: "binoculars.fill")
            }
            .buttonStyle(.settings)
            .accessibilityIdentifier("settings.hermesCallsWatch")
            Text("Hermes doesn't check for what your note describes on its own. This opens a new chat asking it to set up scheduled checks that call you when it happens. After you change the note, tap it again to bring the checks up to date.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func rulesField(max: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What's worth a call")
                .scaledFont(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            TextField(
                AppLocalization.string("For example: only if production is down or a deploy fails. Never before 9 am.", table: .voice),
                text: $rulesText,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(3...8)
            .focused($rulesFocused)
            .accessibilityLabel(Text(AppLocalization.string("What's worth a call")))
            .accessibilityIdentifier("settings.hermesCallsRules")
            .onChange(of: rulesText) { _, text in
                if let limited = HermesCallSettingsFormat.limitRules(text, to: max) { rulesText = limited }
            }
            // Kept in the layout, so the caption below doesn't jump as the
            // field gains and loses focus.
            Text(verbatim: "\(rulesText.unicodeScalars.count)/\(max)")
                .scaledFont(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .opacity(rulesFocused ? 1 : 0)
                .accessibilityHidden(!rulesFocused)
            Text("Hermes reads this before each call it decides to make, and calls only if the news fits. Calls you ask for don't depend on it.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func load() async {
        loadFailed = false
        loadFailed = !(await model.load())
    }
}
