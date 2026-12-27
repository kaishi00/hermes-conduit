//  GuestRemindersView.swift
//  Conduit
//
//  Guest access stage 5: the model behind the guest's reminders list, the
//  list screen (Coming up, Paused, the owner's jobs read only), the home row
//  and the arrived reminder card. Creating and editing is done by asking the
//  bot; actions here are pause, resume and delete.

import Combine
import SwiftUI

@MainActor
final class GuestRemindersModel: ObservableObject {
    @Published private(set) var reminders: [GuestReminderRow] = []
    @Published private(set) var others: [GuestReminderJob] = []
    /// The owner has answered once: until then an empty list isn't "no reminders yet".
    @Published private(set) var loaded = false
    /// The last refresh failed: the previous list stays shown.
    @Published private(set) var refreshFailed: String?
    /// The last action was refused, in the guest's words.
    @Published private(set) var actionError: String?
    /// Rows with an action in flight: those rows are disabled.
    @Published private(set) var inFlight: Set<String> = []

    let session: GuestSession
    private let ownerInbox: String
    private let deviceID: String
    /// The grant the shown list was read under (GuestSession.grantGeneration).
    private var grant: Int
    /// Requests by the order they were asked in, and the one the shown list is from.
    private var asked = 0
    private var shown = 0
    /// The last request asked for when the last refusal came: only a list asked for after it takes its words away.
    private var refused = 0

    @MainActor init(session: GuestSession) {
        self.session = session
        self.ownerInbox = session.access.ownerInbox
        self.deviceID = session.access.deviceID
        self.grant = session.grantGeneration
    }

    /// Still the same live sign-in this model was made for, and the bots its list was read under.
    var isCurrent: Bool {
        session.isLive && session.access.ownerInbox == ownerInbox && session.access.deviceID == deviceID
            && session.grantGeneration == grant
    }

    /// The owner shared or took back a bot: nothing read before it stays, and an answer still coming changes nothing.
    private func startOverIfGrantChanged() {
        guard session.grantGeneration != grant else { return }
        grant = session.grantGeneration
        reminders = []
        others = []
        loaded = false
        refreshFailed = nil
        actionError = nil
    }

    /// What a request was asked under, so its answer can be told from a later one's or another sharing's.
    private struct Ask { let grant: Int; let order: Int }

    private func ask() -> Ask {
        asked += 1
        return Ask(grant: grant, order: asked)
    }

    private func isCurrent(_ ask: Ask) -> Bool { isCurrent && ask.grant == grant }

    /// Shows a request's list. False when a later request's is shown already: then this one says how
    /// things were before it.
    private func take(_ list: GuestRemindersList, from ask: Ask) -> Bool {
        guard ask.order > shown else { return false }
        shown = ask.order
        reminders = list.reminders
        others = list.others
        loaded = true
        refreshFailed = nil
        return true
    }

    /// Loads the list. Without the feature, no request is made and nothing stays shown.
    func load() async {
        startOverIfGrantChanged()
        guard session.access.takesReminders else {
            reminders = []
            others = []
            loaded = false
            refreshFailed = nil
            return
        }
        guard isCurrent else { return }
        refreshFailed = nil
        await read()
    }

    /// `follow`: the read an action's own answer asks for, which leaves that action's refusal standing.
    private func read(follow: Bool = false) async {
        let ask = self.ask()
        do {
            let list = try await session.reminders()
            guard isCurrent(ask) else { return }
            if take(list, from: ask), !follow, ask.order > refused { actionError = nil }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(ask), ask.order > shown else { return }
            refreshFailed = GuestReminders.refreshFailure((error as? GuestRequestError)?.code ?? "unavailable",
                                                          owner: session.access.ownerName)
        }
    }

    @discardableResult
    func pause(_ row: GuestReminderRow) async -> Bool {
        await perform(.pause, row)
    }

    @discardableResult
    func resume(_ row: GuestReminderRow) async -> Bool {
        await perform(.resume, row)
    }

    @discardableResult
    func delete(_ row: GuestReminderRow) async -> Bool {
        await perform(.delete, row)
    }

    private func perform(_ action: GuestRemindersAction, _ row: GuestReminderRow) async -> Bool {
        // A row from before the sharing changed may still be on screen: its tap does nothing.
        guard session.access.takesReminders, isCurrent, reminders.contains(where: { $0.id == row.id }),
              !inFlight.contains(row.id) else { return false }
        inFlight.insert(row.id)
        actionError = nil
        defer { inFlight.remove(row.id) }
        let ask = self.ask()
        do {
            let list: GuestRemindersList
            switch action {
            case .pause: list = try await session.pauseReminder(id: row.id)
            case .resume: list = try await session.resumeReminder(id: row.id)
            case .delete: list = try await session.deleteReminder(id: row.id)
            case .list: list = try await session.reminders()
            }
            // A reply for an owner left, revoked or switched away from changes nothing.
            guard isCurrent(ask) else { return false }
            // Overtaken by a later answer, which may not know of this change.
            if !take(list, from: ask) { await read(follow: true) }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrent(ask) else { return false }
            let code = (error as? GuestRequestError)?.code ?? "unavailable"
            actionError = GuestReminders.refusal(code, owner: session.access.ownerName)
            refused = asked
            guard code == "gone" else { return false }
            // Deleted meanwhile or not theirs: read again; a delete counts as done.
            if action == .delete { reminders.removeAll { $0.id == row.id } }
            await read(follow: true)
            return action == .delete
        }
    }
}

/// Changes with the day or this device's time zone, also when that happened while the app was away. The views that say
/// "Today" or a time watch it, so one left open never says "Tomorrow" a day late.
@MainActor
final class GuestDayChange: ObservableObject {
    static let shared = GuestDayChange()

    @Published private(set) var count = 0
    private var watching: AnyCancellable?

    init(center: NotificationCenter = .default) {
        watching = center.publisher(for: UIApplication.significantTimeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.count += 1 }
    }
}

/// The guest home's Reminders row: opens the list and shows the next one, or how to add one.
struct GuestRemindersHomeRow: View {
    @ObservedObject var day = GuestDayChange.shared
    @ObservedObject var session: GuestSession
    let botName: String
    var downloads: GuestDownloads? = nil
    let open: () -> Void
    @StateObject private var model: GuestRemindersModel

    @MainActor init(session: GuestSession, botName: String, downloads: GuestDownloads? = nil, open: @escaping () -> Void) {
        self.session = session
        self.botName = botName
        self.downloads = downloads
        self.open = open
        _model = StateObject(wrappedValue: GuestRemindersModel(session: session))
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Label(AppLocalization.string("Reminders"), systemImage: "bell.badge")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                // Until the owner has answered, nothing says there are none.
                if model.loaded {
                    Text(verbatim: GuestReminders.homeSubtitle(reminders: model.reminders, now: Date(),
                                                               botName: botName))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("guest.reminders")
        // Again when one comes round, is changed on the list, or may have been set in a chat: the next one is another.
        .task(id: session.remindersHomeKey) { await model.load() }
    }
}

/// The reminders screen: Coming up and Paused sections, the owner's jobs
/// read only, actions on the guest's own rows, and loading/offline/refusal lines.
struct GuestRemindersView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var session: GuestSession
    @StateObject private var model: GuestRemindersModel
    let botName: String
    let downloads: GuestDownloads?

    @MainActor init(session: GuestSession, botName: String, downloads: GuestDownloads? = nil) {
        self.session = session
        self.botName = botName
        self.downloads = downloads
        _model = StateObject(wrappedValue: GuestRemindersModel(session: session))
    }

    var body: some View {
        List {
            if !model.loaded, model.refreshFailed == nil {
                ProgressView(AppLocalization.string("Loading…"))
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("guest.reminders.loading")
            } else {
                if let notice = model.refreshFailed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: notice)
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                        Button(AppLocalization.string("Try again")) {
                            Task { await model.load() }
                        }
                        .scaledFont(.footnote)
                    }
                    .accessibilityIdentifier("guest.reminders.refresh-failed")
                }
                if let notice = model.actionError {
                    Text(verbatim: notice)
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("guest.reminders.action-error")
                }
                if remindersShowOnlyWhenOpen {
                    Text(verbatim: String(format: AppLocalization.string(
                        "Reminders show only while Conduit is open. Turn on notifications for %@ in Settings > Notifications.",
                        table: .rooms), session.access.ownerName))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("guest.reminders.notifications-off")
                }
                if model.reminders.isEmpty {
                    if model.loaded { emptySection }
                } else {
                    let coming = model.reminders.filter { !$0.paused }
                    let paused = model.reminders.filter(\.paused)
                    if !coming.isEmpty {
                        Section {
                            ForEach(coming) { row in rowView(row) }
                        } header: {
                            Text(AppLocalization.string("Coming up", table: .rooms))
                        }
                    }
                    if !paused.isEmpty {
                        Section {
                            ForEach(paused) { row in rowView(row) }
                        } header: {
                            Text(AppLocalization.string("Paused"))
                        }
                    }
                }
                if !model.others.isEmpty {
                    Section {
                        ForEach(Array(model.others.enumerated()), id: \.offset) { _, job in
                            GuestReminderJobRow(job: job, session: session, downloads: downloads)
                        }
                    } header: {
                        Text(verbatim: String(format: AppLocalization.string("Set by %@", table: .rooms),
                                              session.access.ownerName))
                    }
                }
                if !model.reminders.isEmpty {
                    Section {
                        Text(verbatim: String(format: AppLocalization.string("To add or change one, ask %@.", table: .rooms),
                                              botName))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("guest.reminders.footer")
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(Text(AppLocalization.string("Reminders")))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: session.access.takesReminders) { _, takes in
            // The owner's plugin takes reminders no longer: the home shows no row for them either, and trying again can't help.
            if !takes { dismiss() }
        }
        .task(id: session.remindersKey) { await model.load() }
        .refreshable { await model.load() }
    }

    private var remindersShowOnlyWhenOpen: Bool {
        session.access.takesPush && !GuestNotifications.isOn(session.access, push: PushNotificationService.shared)
    }

    private var emptySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(AppLocalization.string("No reminders yet", table: .rooms))
                    .scaledFont(.body.weight(.medium))
                Text(verbatim: String(format: AppLocalization.string(
                    "Ask %@ to remind you of something, like \"Remind me to call Mum at five.\"", table: .rooms), botName))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("guest.reminders.empty")
        }
    }

    private func rowView(_ row: GuestReminderRow) -> some View {
        GuestReminderRowView(row: row, session: session, downloads: downloads, busy: model.inFlight.contains(row.id))
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if !model.inFlight.contains(row.id) {
                    Button {
                        Task { if row.paused { await model.resume(row) } else { await model.pause(row) } }
                    } label: {
                        Label(row.paused ? AppLocalization.string("Resume") : AppLocalization.string("Pause"),
                              systemImage: row.paused ? "play.fill" : "pause.fill")
                    }
                    .tint(.conduitAccent)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !model.inFlight.contains(row.id) {
                    Button(role: .destructive) {
                        Task { await model.delete(row) }
                    } label: {
                        Label(AppLocalization.string("Delete"), systemImage: "trash")
                    }
                }
            }
            .contextMenu {
                rowActions(row)
            }
            .accessibilityActions {
                rowActions(row)
            }
    }

    @ViewBuilder
    private func rowActions(_ row: GuestReminderRow) -> some View {
        Button(row.paused ? AppLocalization.string("Resume") : AppLocalization.string("Pause")) {
            Task { if row.paused { await model.resume(row) } else { await model.pause(row) } }
        }
        .disabled(model.inFlight.contains(row.id))
        Button(AppLocalization.string("Delete"), role: .destructive) {
            Task { await model.delete(row) }
        }
        .disabled(model.inFlight.contains(row.id))
    }
}

/// One own reminder's row: the words, time in the reader's locale, repeat, bot and arrival.
struct GuestReminderRowView: View {
    @ObservedObject var day = GuestDayChange.shared
    let row: GuestReminderRow
    @ObservedObject var session: GuestSession
    let downloads: GuestDownloads?
    let busy: Bool

    private var bot: GuestBot? { session.access.bots.first { $0.id == row.bot } }
    private var botIndex: Int { session.access.bots.firstIndex { $0.id == row.bot } ?? 0 }
    private var botName: String { bot?.name ?? row.bot }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.text)
                .scaledFont(.body.weight(.medium))
                .lineLimit(3)
            HStack(spacing: 6) {
                let when = GuestReminders.whenText(for: row)
                if let when { Text(verbatim: when) }
                if let words = GuestReminders.repeatText(for: row) {
                    if when != nil { Text(verbatim: "·") }
                    Text(verbatim: words)
                }
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if let bot {
                    GuestBotAvatar(bot: bot, index: botIndex, size: 18, downloads: downloads)
                }
                Text(verbatim: botName)
                Text(verbatim: "·")
                Text(verbatim: GuestReminders.howText(row.how))
                if busy {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
        .opacity(busy ? 0.5 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest.reminders.row")
    }
}

/// The owner's own job, read only: its name and time.
struct GuestReminderJobRow: View {
    @ObservedObject var day = GuestDayChange.shared
    let job: GuestReminderJob
    @ObservedObject var session: GuestSession
    let downloads: GuestDownloads?

    private var botName: String {
        session.access.bots.first { $0.id == job.bot }?.name ?? job.bot
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: job.name)
                .scaledFont(.body.weight(.medium))
            HStack(spacing: 6) {
                Text(verbatim: botName)
                Text(verbatim: "·")
                if let at = job.at {
                    Text(verbatim: GuestReminders.timeText(for: at))
                } else if job.paused {
                    Text(verbatim: AppLocalization.string("Paused"))
                }
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest.reminders.other")
    }
}

/// A `guest.reminder` that came round: words, bot and time, with Done to dismiss.
struct GuestArrivedReminderCard: View {
    @ObservedObject var day = GuestDayChange.shared
    let reminder: GuestArrivedReminder
    @ObservedObject var session: GuestSession
    var downloads: GuestDownloads? = nil
    /// Opens the chat it was also written into, when it has one.
    var openChat: (() -> Void)? = nil

    private var bot: GuestBot? { session.access.bots.first { $0.id == reminder.bot } }
    private var botIndex: Int { session.access.bots.firstIndex { $0.id == reminder.bot } ?? 0 }
    private var botName: String { bot?.name ?? reminder.bot }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                if let bot {
                    GuestBotAvatar(bot: bot, index: botIndex, size: 28, downloads: downloads)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: reminder.text)
                        .scaledFont(.body.weight(.medium))
                        .lineLimit(4)
                    Text(verbatim: String(format: AppLocalization.string("%1$@ · %2$@", table: .rooms),
                                          botName, GuestReminders.timeText(for: reminder.due)))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if reminder.chat != nil { openChat?() }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(reminder.chat != nil ? .isButton : [])
            Button(AppLocalization.string("Done")) {
                session.dismissArrivedReminder(id: reminder.id)
            }
            .scaledFont(.footnote.weight(.semibold))
            .accessibilityIdentifier("guest.arrived.done")
        }
        .padding(10)
        .background(Color.conduitAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}
