//
//  PhoneSettingsViews.swift
//  Conduit
//
//  Settings > Calendar & phone: opt-in sharing of the calendar, reminders,
//  Focus and phone status with one Hermes profile, and how Hermes' calendar
//  changes are handled. Also the card that asks the user about a change
//  Hermes wants, and the banner after one went in without asking.
//

import ContactsUI
import SwiftUI
import UIKit

struct PhoneSettingsPage: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var engine: PhoneSyncEngine
    @ObservedObject var appLanguage = AppLanguageStore.shared

    @State private var choices = PhoneSyncPreferences(calendar: .full, reminders: true, status: true, focus: true)
    @State private var loadedPreferences = false
    @State private var showsConsent = false
    @State private var showsTurnOff = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var calendars: [PhoneCalendarRow] = []
    @State private var showsCalendars = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The voice mode whose switch is waiting on the user's yes.
    @State private var askingVoiceMode: LiveVoiceModeName?
    /// Loaded on appear (loading prunes and saves).
    @State private var voiceUses = HealthVoiceReadLog()
    /// Limited Contacts access's picker, to let Conduit see picked people.
    @State private var showsContactAccess = false

    private var preferences: PhoneSyncPreferences { engine.preferences }
    private var pluginServes: Bool { appState.notifierPlugin.reports(AppState.phoneSyncCapability) }
    /// An older plugin takes no alarms or people: their switches wait for it.
    /// A switch left on stays visible so it can be turned off.
    private var showsAlarms: Bool {
        (engine.alarmSource.isSupported || choices.alarms)
            && (appState.notifierPlugin.reports(AppState.phoneAlarmsCapability) || choices.alarms)
    }
    private var showsPeople: Bool {
        appState.notifierPlugin.reports(AppState.phoneContactsCapability) || choices.contacts
    }
    private var showsContactEdits: Bool {
        appState.notifierPlugin.reports(AppState.phoneContactEditsCapability) || choices.contactsEdit
    }
    private var takesContactDates: Bool {
        appState.notifierPlugin.reports(AppState.phoneContactDatesCapability)
    }
    /// Also while one is on, so it can be turned off when the plugin went back.
    private var showsContactDates: Bool {
        takesContactDates || engine.people.contains { $0.sharedDates != nil }
    }
    private var showsShortcuts: Bool {
        appState.notifierPlugin.reports(AppState.phoneShortcutsCapability) || choices.shortcuts
    }
    /// Only with the status or Focus shared, and on a plugin that reads it.
    private var showsTurnStatus: Bool {
        (choices.status || choices.focus)
            && (appState.notifierPlugin.reports(AppState.phoneTurnStatusCapability) || choices.turnStatus)
    }
    private var showsPhotos: Bool {
        appState.notifierPlugin.reports(AppState.phonePhotosCapability) || choices.photos
    }
    /// The host lets its other profiles paired with this iPhone read what's
    /// shared (plugin 0.194.0). Left on, it stays so it can be turned off.
    private var showsOtherProfiles: Bool {
        appState.notifierPlugin.reports(AppState.phoneHealthProfilesCapability) || choices.otherProfiles
    }
    @State private var showsAddShortcut = false
    @State private var newShortcutName = ""
    @State private var newShortcutNote = ""

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Calendar & phone for Hermes", table: .phone), symbol: "calendar", tint: .red) {
                Text("Share your calendar, reminders, Focus and phone status with Hermes so your agent can plan around your day, keep your reminders and pick good moments to reach you. It goes straight from this iPhone to your Hermes host, sealed end to end, and never through Conduit's notification relay.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if preferences.isOn {
                    statusRows
                } else if !pluginServes {
                    Text(PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to share your calendar and phone status.", table: .phone)))
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if preferences.isOn || pluginServes {
                calendarSection
                // Runs have their own choice, in Shortcuts.
                if choices.calendar.adds || (choices.reminders && !choices.remindersReadOnly) || choices.alarms {
                    changesSection
                }
                phoneSection
                if showsAlarms { alarmsSection }
                if showsPeople { peopleSection }
                if showsShortcuts { shortcutsSection }
                if showsPhotos { photosSection }
                if preferences.isOn { voiceSection }
                if preferences.isOn, showsOtherProfiles { profilesSection }
                actionSection
            }
        }
        .navigationTitle("Calendar & phone")
        // Sharing turns on after its consent sheet, so the rows it reveals
        // animate on the value rather than in a setter.
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: preferences.isOn)
        .onAppear(perform: load)
        .sheet(isPresented: $showsConsent) {
            PhoneSharingConsentSheet(profile: appState.activeProfile, host: hostLabel) {
                showsConsent = false
                turnOn()
            } cancel: {
                showsConsent = false
            }
        }
        .confirmationDialog(
            Text(AppLocalization.string("Let \(askingVoiceMode?.displayName ?? "") use your calendar and reminders?", table: .phone)),
            isPresented: Binding(get: { askingVoiceMode != nil }, set: { if !$0 { askingVoiceMode = nil } }),
            titleVisibility: .visible,
            presenting: askingVoiceMode
        ) { mode in
            Button("Allow") { setVoiceUse(mode, allowed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { mode in
            Text(AppLocalization.string("On a call, what it reads goes to \(mode.company) under its terms. You can turn this off at any time.", table: .phone))
        }
        .confirmationDialog("Turn off sharing?", isPresented: $showsTurnOff, titleVisibility: .visible) {
            Button("Turn off and delete from the host", role: .destructive) { turnOff(delete: true) }
            Button("Turn off, keep data on the host") { turnOff(delete: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Conduit stops sending your calendar, reminders, Focus and phone status, and Hermes can't ask for calendar changes. Deleting removes what this iPhone sent from the host.")
        }
    }

    private var hostLabel: String {
        if let host = appState.connection?.baseUrl, let url = URL(string: host), let name = url.host { return name }
        return appState.connection?.baseUrl ?? ""
    }

    // MARK: Status

    @ViewBuilder
    private var statusRows: some View {
        if let destination = preferences.destination {
            Label(AppLocalization.string("Sharing with \(destination.profile) on \(destination.host)", table: .phone), systemImage: "checkmark.shield")
                .scaledFont(.subheadline)
        }
        if engine.isSyncing {
            Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        } else if let pause = engine.state.pause {
            Text(pause.message(managedBy: appState.pluginManagedBy(forDashboard: preferences.destination?.dashboardID)))
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        } else if let last = engine.state.lastSync {
            Text(AppLocalization.string("Last synced \(last.formatted(.relative(presentation: .named)))", table: .phone))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text("Not synced yet.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        if let error = engine.lastError, engine.state.pause == nil {
            Text(error)
                .scaledFont(.caption)
                .foregroundStyle(.red)
        }
    }

    // MARK: Calendar and reminders

    private var calendarSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Calendar and reminders", table: .phone), symbol: "calendar", tint: .conduitAccent) {
            ConduitMenuPicker(
                value: choices.calendar,
                choices: PhoneCalendarAccess.allCases.map { (id: $0, title: $0.title) },
                onSelect: { binding(\.calendar).wrappedValue = $0 }
            ) {
                Text("Calendar").foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("settings.phone.calendar")
            Text(calendarCaption)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if choices.calendar.reads {
                ConduitMenuPicker(
                    value: choices.window,
                    choices: PhoneCalendarWindow.allCases.map { (id: $0, title: $0.title) },
                    onSelect: { binding(\.window).wrappedValue = $0 }
                ) {
                    Text("Share").foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: binding(\.reminders)) {
                Label("Reminders", systemImage: "checklist")
            }
            .accessibilityIdentifier("settings.phone.reminders")
            if choices.reminders {
                Toggle("Read only", isOn: binding(\.remindersReadOnly))
                    .scaledFont(.subheadline)
                    .padding(.leading, 28)
                    .accessibilityLabel(Text("Reminders read only"))
                    .accessibilityHint(Text(AppLocalization.string("Hermes reads your reminders but can't add, change, complete or delete any.", table: .phone)))
                    .accessibilityIdentifier("settings.phone.reminders-read-only")
                Text(choices.remindersReadOnly
                     ? AppLocalization.string("Hermes reads your reminders but can't add, change, complete or delete any.", table: .phone)
                     : AppLocalization.string("Hermes reads your reminders and can ask to add, change or complete them.", table: .phone))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 28)
            }
            if choices.calendar.reads || choices.reminders {
                Toggle("Include notes and attendees", isOn: binding(\.details))
                if choices.details, choices.calendar.reads {
                    Toggle("Include attendees' email addresses", isOn: binding(\.attendeeEmails))
                        .scaledFont(.subheadline)
                        .padding(.leading, 28)
                }
                Text("Without these, Hermes gets titles, times, places and lists, not what's written in notes or who's invited.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if preferences.isOn, !calendars.isEmpty {
                // Not a DisclosureGroup: outside a List it indents its rows
                // without narrowing them, so their switches ran off the card.
                Button {
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { showsCalendars.toggle() }
                } label: {
                    HStack {
                        Text(verbatim: AppLocalization.string("Calendars and lists", table: .phone))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showsCalendars ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(showsCalendars ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")))
                .accessibilityIdentifier("settings.phone.calendars")
                if showsCalendars {
                    ForEach(calendars) { row in
                        Toggle(isOn: calendarBinding(row)) {
                            Text(row.title)
                        }
                        .scaledFont(.subheadline)
                    }
                }
            }
        }
    }

    private var calendarCaption: String {
        switch choices.calendar {
        case .full:
            return AppLocalization.string("Hermes reads events from the last week and the time ahead you choose, and can ask to add or change them.", table: .phone)
        case .readOnly:
            return AppLocalization.string("Hermes reads events from the last week and the time ahead you choose, but can't add, change or delete any. Good for calendars you share with other people.", table: .phone)
        case .writeOnly:
            return AppLocalization.string("Hermes can ask to add events but can't read your calendar.", table: .phone)
        case .off:
            return AppLocalization.string("Hermes doesn't see your calendar.", table: .phone)
        }
    }

    private var changesSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Changes from Hermes"), symbol: "calendar.badge.plus", tint: .conduitAccent) {
            ConduitMenuPicker(
                value: choices.autoAdd,
                choices: [
                    (id: false, title: AppLocalization.string("Ask me each time", table: .phone)),
                    (id: true, title: AppLocalization.string("Add without asking", table: .phone))
                ],
                onSelect: { binding(\.autoAdd).wrappedValue = $0 }
            ) {
                Text("New events and reminders").foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("settings.phone.auto-add")
            Text("Hermes always asks before it changes or deletes anything. Without asking, new items go in when Conduit next runs, with Undo. In a voice call, Hermes asks you out loud.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var phoneSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Focus and phone status", table: .phone), symbol: "iphone", tint: .conduitAccent) {
            Toggle(isOn: binding(\.focus)) {
                Label("Focus", systemImage: "moon")
            }
            .accessibilityIdentifier("settings.phone.focus")
            Text("Add Conduit to a Focus in Settings > Focus > Focus Filters, give it a name for Hermes such as Work, and choose whether Hermes holds its calls while it's on.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Toggle(isOn: binding(\.status)) {
                Label("Phone status", systemImage: "battery.75percent")
            }
            .accessibilityIdentifier("settings.phone.status")
            Text("Battery and charging, whether CarPlay or headphones are connected, Wi-Fi or cellular, and whether you're walking, driving or still. Only the latest state is kept.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if showsTurnStatus {
                Toggle(isOn: binding(\.turnStatus)) {
                    Text(AppLocalization.string("With each message", table: .phone))
                }
                .accessibilityIdentifier("settings.phone.turn-status")
                Text(AppLocalization.string("Each message you send from Conduit tells Hermes your battery, Low Power Mode, CarPlay and Focus, as shared above, so it can answer to fit.", table: .phone))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Alarms and people

    private var alarmsSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Alarms and timers", table: .phone), symbol: "alarm", tint: .conduitAccent) {
            Toggle(isOn: binding(\.alarms)) {
                Label("Let Hermes set alarms and timers", systemImage: "alarm")
            }
            .accessibilityIdentifier("settings.phone.alarms")
            Text("They ring like the Clock app's, even in Silent mode or a Focus. Hermes asks each time unless new items go in without asking, and always asks before cancelling one. Hermes sees only the alarms it set.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Shortcuts

    private var shortcutsSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Shortcuts"), symbol: "square.2.layers.3d", tint: .conduitAccent) {
            Toggle(isOn: binding(\.shortcuts)) {
                Label("Let Hermes run shortcuts you list", systemImage: "square.2.layers.3d")
            }
            .accessibilityIdentifier("settings.phone.shortcuts")
            Text("Add shortcuts from the Shortcuts app by name, with a note on what each does. Hermes can ask to run one, with some text as its input, and gets back the text it ends with. A run opens the Shortcuts app, so it happens with Conduit open: Hermes' request waits on a card until you tap Run. With Run without asking on, it runs straight away when Conduit is open.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if choices.shortcuts {
                ForEach(choices.shortcutList) { shortcut in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shortcut.name)
                                .scaledFont(.subheadline)
                            if let note = shortcut.note {
                                Text(note)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 4)
                        Button(role: .destructive) {
                            Haptics.selection()
                            var list = choices.shortcutList
                            list.removeAll { $0.id == shortcut.id }
                            binding(\.shortcutList).wrappedValue = list
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(AppLocalization.string("Remove \(shortcut.name)")))
                    }
                }
                Button {
                    Haptics.selection()
                    newShortcutName = ""
                    newShortcutNote = ""
                    showsAddShortcut = true
                } label: {
                    Label("Add a shortcut", systemImage: "plus.circle")
                }
                .disabled(choices.shortcutList.count >= PhoneShortcut.maximum)
                .accessibilityIdentifier("settings.phone.shortcuts.add")
                Toggle(isOn: binding(\.shortcutsRunWithoutAsking)) {
                    Text("Run without asking")
                }
                .accessibilityIdentifier("settings.phone.shortcuts.auto")
                Text("When Conduit is open, a shortcut Hermes asks for runs straight away. When it isn't, it waits on its card.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .alert("Add a shortcut", isPresented: $showsAddShortcut) {
            TextField("Name in Shortcuts", text: $newShortcutName)
            TextField("What it does (optional)", text: $newShortcutNote)
            Button("Add") {
                guard let shortcut = PhoneShortcut(name: newShortcutName, note: newShortcutNote) else { return }
                var list = choices.shortcutList.filter { $0.id != shortcut.id }
                list.append(shortcut)
                binding(\.shortcutList).wrappedValue = list
            }
            .disabled(newShortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Type its name exactly as the Shortcuts app shows it.")
        }
    }

    private var photosSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Photos", table: .phone), symbol: "photo.on.rectangle", tint: .conduitAccent) {
            Toggle(isOn: binding(\.photos)) {
                Label("Let Hermes search your photos", systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("settings.phone.photos")
            Text("Conduit describes each photo on this iPhone, a few at a time while it's open: what's in it (Apple's on-device labels), words in the picture, the town or area, and when it was taken. Only that description goes to your Hermes host, for your newest 5,000 photos, never the photo itself.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("To name the town or area, Conduit looks up the photo's location with Apple's map service. The description also says whether it's a favorite or a screenshot, and its size.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("When Hermes wants to see a photo, it shows on a card and goes to your host only if you tap Send.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if choices.photos, preferences.photos {
                let progress = engine.photoSource.progress
                if progress.total > 0 {
                    Text(AppLocalization.string("Photos described so far: \(Int(progress.described))", table: .phone))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if engine.photoSource.access == .limited {
                    Text("Conduit sees only the photos you chose for it. To let Hermes search them all, allow full access for Conduit in Settings.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var peopleSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("People"), symbol: "person.2", tint: .conduitAccent) {
            Toggle(isOn: binding(\.contacts)) {
                Label("Share the people you pick", systemImage: "person.2")
            }
            .accessibilityIdentifier("settings.phone.contacts")
            Text("Pick the people Hermes should know, and say who they are to you, such as wife or boss, so \"text my wife\" or \"Mum's birthday\" just works. Hermes gets their name, phone numbers, email addresses and birthday. Conduit reads only the people you pick here, nothing else in your contacts.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("Their nickname and company go too, when the contact has them.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if appState.pulseBringsUpBirthdays {
                Text("With Pulse and its memory on, it brings up their birthdays two weeks ahead, the day before and on the day.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if choices.contacts, showsContactDates {
                Text(AppLocalization.string("If a card has an anniversary, or a birthday in another calendar such as the Chinese or Hebrew one, it shows under their name with a switch. Hermes gets it only while that switch is on. An anniversary counts only under Contacts' own anniversary label, not one you typed. If one is missing, pick the person again.", table: .phone))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.phone.contacts.dates")
                if appState.pulseBringsUpBirthdays {
                    Text(AppLocalization.string("Pulse brings up the ones you turn on the same way.", table: .phone))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if choices.contacts, showsContactEdits {
                Toggle(isOn: binding(\.contactsEdit)) {
                    Text("Let Hermes ask to add or change contacts")
                }
                .accessibilityIdentifier("settings.phone.contacts.edit")
                Text("Hermes can ask to add someone to your contacts, or change or delete the card of someone you picked here. Each waits on a card for your yes. Changing contacts needs Contacts access.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if choices.contacts {
                ForEach(engine.people) { person in
                    PhonePersonRow(person: person, problem: engine.peopleProblems[person.id],
                                   dates: person.offeredDates(pluginTakesThem: takesContactDates),
                                   shareDate: { date, on in
                                       var people = engine.people
                                       guard let index = people.firstIndex(where: { $0.id == person.id }) else { return }
                                       Haptics.selection()
                                       people[index].share(date, on)
                                       engine.savePeople(people)
                                       syncPeople()
                                   },
                                   allowAccess: { showsContactAccess = true }) { relation in
                        var people = engine.people
                        guard let index = people.firstIndex(where: { $0.id == person.id }) else { return }
                        people[index].relation = relation.isEmpty ? nil : String(relation.prefix(PhonePerson.relationLength))
                        engine.savePeople(people)
                        syncPeople()
                    } remove: {
                        Haptics.selection()
                        engine.savePeople(engine.people.filter { $0.id != person.id })
                        syncPeople()
                    }
                }
                Button {
                    Haptics.selection()
                    PhoneContactPicker.present { contacts in
                        let picked = contacts.compactMap { PhonePerson(contact: $0) }
                        engine.savePeople(PhonePeopleStore.merging(picked, into: engine.people))
                        syncPeople()
                    }
                } label: {
                    Label("Add people", systemImage: "person.badge.plus")
                }
                .accessibilityIdentifier("settings.phone.contacts.add")
                if engine.people.count >= PhonePerson.maximum {
                    Text(AppLocalization.string("You've picked \(String(PhonePerson.maximum)) people, the most Conduit keeps. You can still pick one of them again to bring in what their card says now.", table: .phone))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.phone.contacts.full")
                }
                if engine.peopleUnsaved {
                    Text(AppLocalization.string("Conduit couldn't keep this on the phone. Unlock your iPhone, then try again.", table: .phone))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.phone.contacts.unsaved")
                }
                if !engine.people.isEmpty { peopleUpdates }
            }
        }
        .task(id: choices.contacts) {
            if choices.contacts { await engine.refreshPeople() }
        }
        // Back from the Settings app, where access may have changed.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            guard choices.contacts else { return }
            Task { await engine.refreshPeople() }
        }
        .modifier(PhoneContactAccessPicker(isPresented: $showsContactAccess) {
            Task {
                await engine.refreshPeople()
                syncPeople()
            }
        })
    }

    /// Whether edits made in Contacts reach Hermes, and how to let them.
    @ViewBuilder
    private var peopleUpdates: some View {
        switch engine.contactsAccess {
        case .notAsked:
            Text("Conduit has what each card said when you picked them. To bring in edits you make in Contacts, let Conduit read the people you pick.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Button {
                Haptics.selection()
                Task {
                    await engine.requestContactsAccess()
                    syncPeople()
                }
            } label: {
                Label("Keep them up to date", systemImage: "arrow.triangle.2.circlepath")
            }
            .accessibilityIdentifier("settings.phone.contacts.access")
        case .denied:
            Text("Edits you make in Contacts reach Hermes only when you pick the person again. To bring them in at each sync, allow Contacts for Conduit in Settings.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Button(AppLocalization.string("Open Settings")) {
                SystemSettings.open(.contacts)
            }
            .scaledFont(.subheadline)
        case .limited, .full:
            Text("Each sync reads the people you picked again, so edits you make in Contacts reach Hermes.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func syncPeople() {
        guard preferences.isOn, preferences.contacts else { return }
        Task { await appState.runPhoneSync(reason: .manual) }
    }

    // MARK: Other profiles

    private var profilesSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Other profiles", table: .phone), symbol: "person.2", tint: .conduitAccent) {
            Toggle("Share with this host's other profiles", isOn: binding(\.otherProfiles))
                .accessibilityIdentifier("settings.phone.other-profiles")
            Text(AppLocalization.string("When this is on, other Hermes profiles on \(preferences.destination?.host ?? hostLabel) that are paired with this iPhone can read your calendar, reminders and phone status, and ask for the same changes.", table: .phone))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Voice

    /// Which live voice modes may use the calendar and phone on a call. Each
    /// is its own yes: what it reads goes to that mode's company.
    private var voiceSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Live voice calls", table: .phone), symbol: "waveform", tint: .conduitAccent) {
            ForEach(LiveVoiceModeName.all, id: \.storageID) { mode in
                Toggle(isOn: voiceBinding(mode)) {
                    Text(verbatim: "\(mode.displayName) (\(mode.company))")
                }
                .accessibilityIdentifier("settings.phone.voice.\(mode.storageID)")
            }
            Text("Let a live voice call read what you share here when you ask, add events and reminders you ask for, and ask you out loud about Hermes' changes. What it reads goes to the company that runs that voice mode, under its terms. Classic voice is Hermes itself and needs nothing here.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("A call starts knowing your phone's battery, CarPlay and Focus, as you share them, so it can keep things short while you drive or focus.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("Conduit on your computer follows these switches too: its live calls on the same Hermes profile may read this, once your iPhone has told your Hermes host.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if !voiceUses.entries.isEmpty {
                Text("Read by this iPhone's calls in the last 7 days")
                    .scaledFont(.subheadline.weight(.semibold))
                    .padding(.top, 4)
                ForEach(voiceUses.entries.suffix(20).reversed()) { entry in
                    HStack {
                        Text(verbatim: "\(entry.modeName): \(entry.action)")
                        Spacer()
                        Text(entry.at.formatted(.relative(presentation: .named)))
                            .foregroundStyle(.secondary)
                    }
                    .scaledFont(.caption)
                }
            }
        }
    }

    private func voiceBinding(_ mode: LiveVoiceModeName) -> Binding<Bool> {
        Binding(
            get: { preferences.letsVoiceUse(mode) },
            set: { on in
                if on {
                    askingVoiceMode = mode
                } else {
                    setVoiceUse(mode, allowed: false)
                }
            }
        )
    }

    private func setVoiceUse(_ mode: LiveVoiceModeName, allowed: Bool) {
        Haptics.selection()
        appState.setPhoneVoiceUse(mode, allowed: allowed)
    }

    private var actionSection: some View {
        VStack(spacing: 10) {
            if preferences.isOn {
                Button {
                    Haptics.selection()
                    Task {
                        await appState.runPhoneSync(reason: .manual)
                        errorMessage = appState.dashboardTicketBridge == nil || appState.activeDashboardID == nil
                            ? DashboardTicketBridgeError.notReady.errorDescription : nil
                        loadCalendars()
                    }
                } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 48)
                }
                .disabled(engine.isSyncing || isWorking)
                .conduitGlassControl(cornerRadius: 17, tint: .conduitAccent.opacity(0.18))
                .accessibilityIdentifier("settings.phone.sync-now")
                Button {
                    showsTurnOff = true
                } label: {
                    Label("Turn off sharing", systemImage: "calendar.badge.minus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 48)
                }
                .disabled(isWorking)
                .conduitGlassControl(cornerRadius: 17, tint: .red.opacity(0.18), prominent: false)
                .accessibilityIdentifier("settings.phone.turn-off")
            } else {
                Button {
                    Haptics.selection()
                    showsConsent = true
                } label: {
                    Label(isWorking ? AppLocalization.string("Turning on…") : AppLocalization.string("Turn on sharing", table: .phone), systemImage: "calendar")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 48)
                        .foregroundStyle(Color.white)
                }
                .disabled(!choices.sharesAnything || isWorking || appState.activeDashboardID == nil)
                .conduitGlassControl(cornerRadius: 17, tint: .conduitAccent, prominent: true)
                .accessibilityIdentifier("settings.phone.turn-on")
            }
            if let errorMessage {
                Text(errorMessage)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Bindings

    private func binding<Value>(_ keyPath: WritableKeyPath<PhoneSyncPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { choices[keyPath: keyPath] },
            set: { value in
                var next = choices
                next[keyPath: keyPath] = value
                if preferences.isOn && !next.sharesAnything {
                    showsTurnOff = true
                    return
                }
                // Animated: Reminders and the details switch reveal rows.
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { choices = next }
                applyIfOn()
            }
        )
    }

    /// A calendar or list is shared unless the user left it out; the list
    /// has hashed ids, so it's matched the way the engine hashes them.
    private func calendarBinding(_ row: PhoneCalendarRow) -> Binding<Bool> {
        let eventKitID = row.eventKitID
        return Binding(
            get: { eventKitID.map { !choices.hiddenCalendars.contains($0) } ?? true },
            set: { shown in
                guard let eventKitID else { return }
                if shown { choices.hiddenCalendars.remove(eventKitID) } else { choices.hiddenCalendars.insert(eventKitID) }
                applyIfOn()
            }
        )
    }

    // MARK: Actions

    private func load() {
        voiceUses = HealthVoiceReadLog.load(key: HealthVoiceReadLog.phoneStorageKey)
        guard !loadedPreferences else { return }
        loadedPreferences = true
        if preferences.isOn { choices = preferences }
        loadCalendars()
    }

    private func loadCalendars() {
        guard preferences.isOn else { return }
        let source = engine.calendarSource
        // EventKit ids are looked up once here, not on every redraw.
        calendars = source.calendars(eventsReadable: source.eventAccess == .full, reminders: source.remindersAuthorized)
            .compactMap { entry in
                guard let id = entry["id"] as? String else { return nil }
                return PhoneCalendarRow(id: id, title: entry["title"] as? String ?? "",
                                        eventKitID: source.eventKitCalendarID(forShared: id))
            }
    }

    private func applyIfOn() {
        guard preferences.isOn else { return }
        let choices = choices
        Task {
            do {
                try await appState.updatePhoneSync(choices)
                errorMessage = nil
                loadCalendars()
            } catch {
                errorMessage = PhoneSyncEngine.describe(error)
                // Not applied (a permission was refused): show what's in effect.
                if preferences.isOn { self.choices = preferences }
            }
        }
    }

    private func turnOn() {
        isWorking = true
        errorMessage = nil
        let choices = choices
        Task {
            do {
                try await appState.turnOnPhoneSync(choices)
                // What was saved: a no to alarms leaves that switch off.
                self.choices = preferences
                Haptics.success()
                loadCalendars()
            } catch {
                errorMessage = PhoneSyncEngine.describe(error)
                Haptics.error()
            }
            isWorking = false
        }
    }

    private func turnOff(delete: Bool) {
        isWorking = true
        errorMessage = nil
        Task {
            let done = await appState.turnOffPhoneSync(deleteFromHost: delete)
            if !done {
                // A profile that turned the plugin off was reached and refused:
                // say how to turn it on (issue 1671).
                errorMessage = appState.phoneSync.deleteRefusedPluginOff.map {
                    AppLocalization.string("Sharing is off. \($0) Conduit deletes the data there once it's on.", table: .phone)
                } ?? AppLocalization.string("Sharing is off. The host couldn't be reached, so Conduit deletes the data there the next time it connects.", table: .phone)
            }
            choices = PhoneSyncPreferences(calendar: .full, reminders: true, status: true, focus: true)
            voiceUses = HealthVoiceReadLog()
            calendars = []
            isWorking = false
        }
    }
}

/// One picked person in Settings: who they are to the user, editable.
struct PhonePersonRow: View {
    let person: PhonePerson
    /// Why the last read from Contacts missed them, if it did.
    var problem: PhonePersonProblem?
    /// The dates on their card to offer, each with its own switch.
    var dates: [PhoneContactDate] = []
    var shareDate: (PhoneContactDate, Bool) -> Void = { _, _ in }
    /// Opens limited Contacts access's picker.
    var allowAccess: () -> Void = {}
    let save: (String) -> Void
    let remove: () -> Void
    @State private var relation = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            card
            ForEach(dates) { dateSwitch($0) }
        }
    }

    private func dateSwitch(_ date: PhoneContactDate) -> some View {
        let words = PhoneDateWords(date)
        return Toggle(isOn: Binding(get: { person.shares(date) }, set: { shareDate(date, $0) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(words.title)
                    .scaledFont(.subheadline)
                if let next = words.next {
                    Text(next)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        // VoiceOver may land on a switch without passing the name above it.
        .accessibilityLabel(Text(verbatim: [words.title, person.name, words.next].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityIdentifier("settings.phone.contacts.date.\(date.kind.rawValue).\(date.month)-\(date.day)\(date.year.map { "-\($0)" } ?? "")")
    }

    private var card: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(person.name)
                    .scaledFont(.subheadline)
                TextField("Who they are to you", text: $relation)
                    .scaledFont(.caption)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .accessibilityLabel(Text(AppLocalization.string("Relation to \(person.name)", table: .phone)))
                    .onSubmit { save(relation.trimmingCharacters(in: .whitespacesAndNewlines)) }
                if let problem { problemNote(problem) }
            }
            Spacer(minLength: 4)
            Button(role: .destructive, action: remove) {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(AppLocalization.string("Remove \(person.name)")))
        }
        .onAppear { relation = person.relation ?? "" }
        .onChange(of: person.relation) { _, value in relation = value ?? "" }
        .onChange(of: relation) { _, value in
            // No longer than the host keeps.
            if value.count > PhonePerson.relationLength { relation = String(value.prefix(PhonePerson.relationLength)) }
        }
        .onDisappear {
            let typed = relation.trimmingCharacters(in: .whitespacesAndNewlines)
            if typed != (person.relation ?? "") { save(typed) }
        }
    }

    @ViewBuilder
    private func problemNote(_ problem: PhonePersonProblem) -> some View {
        switch problem {
        case .notShared:
            Label("Conduit can't see this contact, so edits to it don't reach Hermes. Hermes keeps what Conduit last read.",
                  systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
            // Only where the picker is attached (not the iPad app on a Mac).
            if PhoneContactAccessPicker.isAvailable() {
                Button("Let Conduit see them", action: allowAccess)
                    .scaledFont(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        case .notFound:
            Label("This contact isn't in Contacts any more. Hermes keeps what Conduit last read.",
                  systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        case .unreadable:
            Label("Contacts couldn't be read just now. Hermes keeps what Conduit last read.",
                  systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        }
    }
}

/// What a date's switch says before anything is shared: what it is, and the
/// day it next falls on.
struct PhoneDateWords {
    let title: String
    let next: String?

    init(_ date: PhoneContactDate, now: Date = Date(), timeZone: TimeZone = .current,
         locale: Locale = AppLocalization.formattingLocale) {
        switch date.kind {
        case .birthday:
            let calendar = PhoneContactDate.identifier(of: date.calendar).flatMap { locale.localizedString(for: $0) } ?? ""
            title = AppLocalization.string("Share birthday (\(calendar))", table: .phone)
        case .anniversary:
            title = AppLocalization.string("Share anniversary", table: .phone)
        }
        // The days are GMT's (PhoneContactDate.days).
        let style = Date.FormatStyle(date: .long, time: .omitted, locale: locale,
                                     calendar: Calendar(identifier: .gregorian), timeZone: PhoneContactDate.gmt)
        next = date.days(after: now, in: timeZone, count: 1).first
            .map { AppLocalization.string("Next: \($0.formatted(style))", table: .phone) }
    }
}

/// Limited Contacts access's own picker (iOS 18 and later), where the user
/// adds people Conduit may see.
///
/// The iPad app on a Mac has no limited access, and its ContactsUI lacks the
/// picker's type: resolving it there aborts the app as Settings draws (ASC
/// crash logs, builds 277 and 280). So the picker's type lives only behind
/// `picker(_:)`, behind AnyView, and is never touched on a Mac.
private struct PhoneContactAccessPicker: ViewModifier {
    @Binding var isPresented: Bool
    var onMac = ProcessInfo.processInfo.isiOSAppOnMac
    let done: () -> Void

    /// Whether the picker can be attached here, so a button that opens it
    /// shows only where it will open (#3371).
    static func isAvailable(onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        !onMac
    }

    func body(content: Content) -> AnyView {
        if Self.isAvailable(onMac: onMac) {
            return picker(content)
        }
        return AnyView(content)
    }

    private func picker(_ content: Content) -> AnyView {
        AnyView(content.contactAccessPicker(isPresented: $isPresented) { _ in done() })
    }
}

/// What the user agrees to before anything leaves the phone (App Review 5.1.2(i)).
struct PhoneSharingConsentSheet: View {
    let profile: String
    let host: String
    let accept: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "calendar")
                        .font(.system(size: 44))
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text("Share your calendar and phone with Hermes?")
                        .scaledFont(.title2.weight(.semibold))
                    Label(AppLocalization.string("Conduit sends what you chose to the \(profile) profile on \(host), sealed end to end. It never goes through Conduit's notification relay, and Conduit's developer can't see it.", table: .phone), systemImage: "lock.shield")
                    Label("Your agent reads it when you ask, or when a task you set up needs it. Whatever it reads goes to the AI model provider your Hermes uses, under that provider's terms. If your Hermes is hosted by someone else, such as Hermes Cloud, they can read it too.", systemImage: "sparkles")
                    Label("Events can include other people's names. Notes, attendees and email addresses stay on this iPhone unless you turn them on.", systemImage: "person.2")
                    Label("Hermes can only ask for calendar changes. You approve each one unless you choose to let new items in without asking, and changes or deletions always ask.", systemImage: "hand.raised")
                    Label("Alarms and timers Hermes sets ring even in Silent mode or a Focus. People are shared only if you pick them.", systemImage: "alarm")
                    Label("You can turn sharing off at any time in Settings > Calendar & phone and delete what was sent from the host.", systemImage: "calendar.badge.minus")
                }
                .scaledFont(.subheadline)
                .padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button(action: accept) {
                        Text("Continue")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6).frame(minHeight: 48)
                            .foregroundStyle(Color.white)
                    }
                    .conduitGlassControl(cornerRadius: 17, tint: .conduitAccent, prominent: true)
                    .accessibilityIdentifier("settings.phone.consent.continue")
                    Button("Cancel", action: cancel)
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - Changes from Hermes

/// What a change does, in words, for the card and for voice.
enum PhoneChangeWording {
    static func headline(_ change: PhoneChange) -> String {
        switch change.kind {
        case .addEvent: return AppLocalization.string("Hermes wants to add an event")
        case .updateEvent: return AppLocalization.string("Hermes wants to change an event", table: .phone)
        case .deleteEvent: return AppLocalization.string("Hermes wants to delete an event", table: .phone)
        case .addReminder: return AppLocalization.string("Hermes wants to add a reminder")
        case .updateReminder: return AppLocalization.string("Hermes wants to change a reminder")
        case .completeReminder:
            return change.fields.completed == false
                ? AppLocalization.string("Hermes wants to reopen a reminder", table: .phone)
                : AppLocalization.string("Hermes wants to mark a reminder done", table: .phone)
        case .deleteReminder: return AppLocalization.string("Hermes wants to delete a reminder", table: .phone)
        case .setAlarm: return AppLocalization.string("Hermes wants to set an alarm")
        case .setTimer: return AppLocalization.string("Hermes wants to start a timer")
        case .cancelAlarm: return AppLocalization.string("Hermes wants to cancel an alarm")
        case .runShortcut: return AppLocalization.string("Hermes wants to run a shortcut")
        case .addContact: return AppLocalization.string("Hermes wants to add a contact")
        case .updateContact: return AppLocalization.string("Hermes wants to change a contact")
        case .deleteContact: return AppLocalization.string("Hermes wants to delete a contact")
        case .sendPhoto: return AppLocalization.string("Hermes wants to see a photo")
        }
    }

    /// An alarm or timer in a line: "Wake up · 06:30 weekdays", "Pasta · 10 min".
    static func alarmSummary(_ fields: PhoneChangeFields, kind: PhoneChange.Kind) -> String {
        var parts: [String] = []
        if let label = fields.label { parts.append(label) }
        if kind == .setTimer, let seconds = fields.seconds {
            parts.append(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
        } else if let at = fields.at {
            parts.append(at.formatted(date: .abbreviated, time: .shortened))
        } else if let time = fields.time {
            let clock = Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date())
                .map { $0.formatted(date: .omitted, time: .shortened) } ?? time.text
            parts.append([clock, days(fields.repeats)].compactMap { $0 }.joined(separator: " "))
        }
        if parts.isEmpty {
            parts.append(kind == .setTimer ? AppLocalization.string("Timer", table: .phone) : AppLocalization.string("Alarm", table: .phone))
        }
        return parts.joined(separator: " · ")
    }

    /// The days a repeating alarm rings, in words.
    static func days(_ repeats: [String]?) -> String? {
        guard let repeats, !repeats.isEmpty else { return nil }
        let set = Set(repeats)
        if set.count == 7 { return AppLocalization.string("every day", table: .phone) }
        if set == ["mon", "tue", "wed", "thu", "fri"] { return AppLocalization.string("weekdays") }
        if set == ["sat", "sun"] { return AppLocalization.string("weekends") }
        let symbols = Calendar.current.shortWeekdaySymbols
        return PhoneChangeFields.weekdays.enumerated().compactMap { index, day in
            // shortWeekdaySymbols starts on Sunday.
            set.contains(day) ? symbols[(index + 1) % 7] : nil
        }.joined(separator: ", ")
    }

    /// The item's title and time, as far as the change says.
    static func detail(_ change: PhoneChange, personName: String? = nil) -> String {
        if change.kind == .setAlarm || change.kind == .setTimer { return alarmSummary(change.fields, kind: change.kind) }
        if change.kind == .runShortcut { return shortcutSummary(change.fields) }
        if change.kind == .sendPhoto { return photoSummary(change.fields) }
        if change.kind.isContact {
            // Who it's about, then what changes (a new contact's name is in it).
            let edit = change.fields.contact?.summary ?? ""
            if change.kind == .addContact { return edit }
            return [personName ?? change.fields.personName, edit.isEmpty ? nil : edit].compactMap { $0 }.joined(separator: " → ")
        }
        var parts: [String] = []
        if let title = change.fields.title, !title.isEmpty { parts.append(title) }
        let allDay = change.fields.allDay ?? false
        if let start = change.fields.start {
            if allDay {
                parts.append(start.formatted(date: .abbreviated, time: .omitted))
            } else if let end = change.fields.end {
                parts.append(start.formatted(date: .abbreviated, time: .shortened) + "–" + end.formatted(date: .omitted, time: .shortened))
            } else {
                parts.append(start.formatted(date: .abbreviated, time: .shortened))
            }
        }
        if let due = change.fields.due {
            let dueAllDay = change.fields.dueAllDay ?? (change.fields.dueText?.count == 10)
            parts.append(dueAllDay ? due.formatted(date: .abbreviated, time: .omitted) : due.formatted(date: .abbreviated, time: .shortened))
        }
        if let location = change.fields.location, !location.isEmpty { parts.append(location) }
        if let pa = change.fields.placeAlarm {
            let key = pa.proximity == "leave"
                ? AppLocalization.string("leaving %@", table: .phone)
                : AppLocalization.string("arriving at %@", table: .phone)
            parts.append(String(format: key, pa.title))
        } else if change.kind == .updateReminder, change.fields.mentionsPlaceAlarm {
            // Updates only: the host sends every new reminder without a
            // place alarm as null.
            parts.append(AppLocalization.string("removes the place alarm", table: .phone))
        }
        return parts.joined(separator: " · ")
    }

    static func approveTitle(_ change: PhoneChange) -> String {
        switch change.kind {
        case .addEvent, .addReminder: return AppLocalization.string("Add")
        case .deleteEvent, .deleteReminder: return AppLocalization.string("Delete")
        case .completeReminder: return AppLocalization.string("Mark done", table: .phone)
        case .updateEvent, .updateReminder: return AppLocalization.string("Change")
        case .setAlarm: return AppLocalization.string("Set")
        case .setTimer: return AppLocalization.string("Start")
        case .cancelAlarm: return AppLocalization.string("Cancel alarm", table: .phone)
        case .runShortcut: return AppLocalization.string("Run")
        case .addContact: return AppLocalization.string("Add")
        case .updateContact: return AppLocalization.string("Change")
        case .deleteContact: return AppLocalization.string("Delete")
        case .sendPhoto: return AppLocalization.string("Send")
        }
    }

    /// When and where a photo was taken: "4 Aug 2026 · Lisbon, Portugal".
    static func photoSummary(_ fields: PhoneChangeFields) -> String {
        [fields.taken?.formatted(date: .abbreviated, time: .omitted), fields.place].compactMap { $0 }
            .joined(separator: " · ")
    }

    /// A run in a line: the shortcut's name, and the start of its text.
    static func shortcutSummary(_ fields: PhoneChangeFields) -> String {
        let name = fields.shortcut ?? AppLocalization.string("Shortcut", table: .phone)
        guard let input = fields.input?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty else { return name }
        let preview = input.count > shortcutPreviewChars ? String(input.prefix(shortcutPreviewChars)) + "…" : input
        return "\(name) · “\(preview)”"
    }

    static let shortcutPreviewChars = 120

    /// A shortcut's whole input, when the line cuts it short: the card
    /// lets the user read all of it before Run.
    static func longShortcutInput(_ fields: PhoneChangeFields) -> String? {
        guard let input = fields.input?.trimmingCharacters(in: .whitespacesAndNewlines),
              input.count > shortcutPreviewChars else { return nil }
        return input
    }

    static func symbol(_ kind: PhoneChange.Kind) -> String {
        if kind == .setTimer { return "timer" }
        if kind == .runShortcut { return "square.2.layers.3d" }
        if kind == .sendPhoto { return "photo" }
        if kind.isContact { return kind == .deleteContact ? "person.crop.circle.badge.minus" : "person.crop.circle.badge.plus" }
        if kind.isAlarm { return "alarm" }
        return kind.isEvent ? "calendar.badge.plus" : "checklist"
    }

    /// Changes whose approve button is the red one.
    static func isRemoval(_ kind: PhoneChange.Kind) -> Bool {
        kind == .deleteEvent || kind == .deleteReminder || kind == .cancelAlarm || kind == .deleteContact
    }
}

/// The card over the app for the oldest change waiting on the user.
struct PhoneChangeCard: View {
    let prompt: PhoneChangePrompt
    let waiting: Int
    /// A photo Hermes asks for, from the library, so the user sees it before Send.
    var photo: (@MainActor (String) async -> UIImage?)?
    /// What a place alarm's name matches on this iPhone.
    var lookUpPlace: @MainActor (String) async throws -> PhoneResolvedPlace = { try await EventKitPhoneSource.lookUpPlace($0) }
    /// Where the place alarm goes: what its name matched, or the user's
    /// pick. Kept by the engine, so a spoken yes uses it too.
    @Binding var place: PhoneResolvedPlace?
    let answer: (Bool) -> Void
    /// A long shortcut input, shown whole before the user taps Run.
    @State private var showsFullInput = false
    @State private var picture: UIImage?
    /// The request `picture` is for: a card that moves on to the next
    /// request never shows the last one's photo.
    @State private var pictureFor: String?
    @State private var pictureMissing = false
    /// Bumped by Try again, to read the photo once more.
    @State private var pictureAttempt = 0

    /// A photo request is sent only once the user sees that photo.
    private var waitsForPicture: Bool {
        prompt.change.kind == .sendPhoto && (picture == nil || pictureFor != prompt.id)
    }

    /// A place alarm is approved only once the user sees where it goes off.
    private var waitsForPlace: Bool { prompt.change.fields.placeAlarm != nil && place == nil }

    var body: some View {
        let change = prompt.change
        VStack(alignment: .leading, spacing: 10) {
            Label(PhoneChangeWording.headline(change), systemImage: PhoneChangeWording.symbol(change.kind))
                .scaledFont(.subheadline.weight(.semibold))
            let detail = prompt.alarmTitle ?? PhoneChangeWording.detail(change, personName: prompt.personName)
            if !detail.isEmpty {
                Text(detail)
                    .scaledFont(.subheadline)
            }
            if let placeAlarm = change.fields.placeAlarm {
                PhonePlaceMatchRow(name: placeAlarm.name, place: $place, lookUp: lookUpPlace)
            }
            if change.kind == .runShortcut, let input = PhoneChangeWording.longShortcutInput(change.fields) {
                if showsFullInput {
                    ScrollView {
                        Text(verbatim: input)
                            .scaledFont(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }
                Button(showsFullInput ? AppLocalization.string("Show less") : AppLocalization.string("Show all")) {
                    showsFullInput.toggle()
                }
                .scaledFont(.caption)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("phone.change.full-input")
            }
            if change.kind == .sendPhoto {
                Group {
                    if let picture, pictureFor == prompt.id {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityLabel(Text(AppLocalization.string("The photo Hermes asks for", table: .phone)))
                    } else if pictureMissing {
                        VStack(spacing: 6) {
                            Text(AppLocalization.string("This photo isn't on your iPhone any more.", table: .phone))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                            // A read that failed for now (iCloud, no connection) may work later.
                            Button(AppLocalization.string("Try again")) { pictureAttempt += 1 }
                                .scaledFont(.caption)
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("phone.change.photo-retry")
                        }
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 80)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 260)
                .task(id: "\(prompt.id)#\(pictureAttempt)") {
                    let asked = prompt.id
                    picture = nil
                    pictureFor = nil
                    pictureMissing = false
                    guard let id = change.photoID, let photo else {
                        pictureMissing = true
                        return
                    }
                    let found = await photo(id)
                    guard !Task.isCancelled, asked == prompt.id else { return }
                    picture = found
                    pictureFor = found == nil ? nil : asked
                    pictureMissing = found == nil
                }
            }
            if let calendar = prompt.calendarTitle, change.kind.isAddition {
                Text(AppLocalization.string("In \(calendar)"))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if let reason = change.reason, !reason.isEmpty {
                Text(reason)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button {
                    Haptics.selection()
                    answer(false)
                } label: {
                    Text("Not now")
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 40)
                }
                .conduitGlassControl(cornerRadius: 14, tint: .secondary.opacity(0.15), prominent: false)
                .accessibilityIdentifier("phone.change.dismiss")
                Button(role: PhoneChangeWording.isRemoval(change.kind) ? .destructive : nil) {
                    Haptics.success()
                    answer(true)
                } label: {
                    Text(PhoneChangeWording.approveTitle(change))
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 40)
                        .foregroundStyle(Color.white)
                }
                .conduitGlassControl(cornerRadius: 14, tint: PhoneChangeWording.isRemoval(change.kind) ? .red : .conduitAccent, prominent: true)
                .disabled(waitsForPicture || waitsForPlace)
                // The tinted glass looks the same disabled.
                .opacity(waitsForPlace ? 0.5 : 1)
                .accessibilityIdentifier("phone.change.approve")
            }
            if waiting > 1 {
                Text(AppLocalization.string("\(Int(waiting - 1)) more waiting"))
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }
}

/// One calendar or reminder list in Settings, by its shared id.
struct PhoneCalendarRow: Identifiable {
    let id: String
    let title: String
    let eventKitID: String?
}

/// Shown after an addition went in without asking, with Undo.
struct PhoneAutoAddedBanner: View {
    let added: PhoneAutoAdded
    let undo: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: added.isAlarm ? "alarm" : added.isEvent ? "calendar.badge.checkmark" : "checklist.checked")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(added.isAlarm ? AppLocalization.string("Hermes set \(added.title)", table: .phone)
                     : added.calendarTitle.map { AppLocalization.string("Hermes added \(added.title) to \($0)", table: .phone) }
                     ?? AppLocalization.string("Hermes added \(added.title)", table: .phone))
                    .scaledFont(.subheadline)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button("Undo", action: undo)
                .scaledFont(.subheadline.weight(.semibold))
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel(Text("Close"))
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 12)
    }
}

/// The card and banner over the app, fed by the phone sync engine.
struct PhoneChangeOverlay: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var engine: PhoneSyncEngine

    var body: some View {
        VStack(spacing: 8) {
            if let prompt = engine.prompts.first {
                PhoneChangeCard(prompt: prompt, waiting: engine.prompts.count,
                                photo: { [engine] id in await engine.photoSource.thumbnail(photoID: id, side: 260) },
                                place: Binding(
                                    get: { [engine] in engine.prompts.first { $0.id == prompt.id }?.change.fields.placeAlarm?.chosen },
                                    set: { [engine] in engine.showPlace($0, for: prompt.id) }
                                )) { approve in
                    Task { await appState.answerPhoneChange(prompt, approve: approve) }
                }
                // Each request its own card, so nothing (a photo) carries over.
                .id(prompt.id)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let added = engine.autoAdded {
                PhoneAutoAddedBanner(added: added) {
                    Task { await engine.undo(added) }
                } close: {
                    engine.autoAdded = nil
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: added.id) {
                    try? await Task.sleep(for: .seconds(8))
                    if engine.autoAdded == added { engine.autoAdded = nil }
                }
            }
        }
        // Nothing showing takes no room: a call screen stacks it in its top inset.
        .padding(.top, engine.prompts.isEmpty && engine.autoAdded == nil ? 0 : 6)
        .animation(.spring(duration: 0.3), value: engine.prompts.first?.id)
        .animation(.spring(duration: 0.3), value: engine.autoAdded?.id)
        .onChange(of: engine.prompts.first?.id) { _, id in
            // The card isn't modal: tell VoiceOver users Hermes is waiting.
            guard id != nil, let prompt = engine.prompts.first else { return }
            let change = prompt.change
            let spoken = [PhoneChangeWording.headline(change), prompt.alarmTitle ?? PhoneChangeWording.detail(change, personName: prompt.personName)].filter { !$0.isEmpty }
            UIAccessibility.post(notification: .announcement, argument: spoken.joined(separator: ". "))
        }
    }
}
