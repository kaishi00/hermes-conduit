import SwiftUI

/// The owner's Live calls switch for each shared bot: the bot's own API
/// billing switch, turned on only after its cost is read.
@MainActor
final class GuestLiveSettings: ObservableObject {
    @Published private(set) var settings: [String: GuestLiveSetting] = [:]
    @Published private(set) var working: Set<String> = []
    @Published private(set) var error: String?

    /// Counts each bot's changes: a read that began before one doesn't undo it.
    private var changes: [String: Int] = [:]
    /// Counts the reads: only the newest one's answer is shown.
    private var reads = 0

    /// A plugin without Live calls, or one that can't be read, shows no switch.
    func load(_ bots: [String], client: GuestsClient) async {
        let before = changes
        reads += 1
        let mine = reads
        var now: [String: GuestLiveSetting] = [:]
        do {
            now = try await client.live(bots: bots) ?? [:]
        } catch let error where !Self.answered(error) {
            return  // the host wasn't reached: what it said last stays
        } catch {}
        guard !Task.isCancelled, mine == reads else { return }
        for bot in bots where changes[bot] != before[bot] { now[bot] = settings[bot] }
        settings = now
    }

    /// Whether the host refused, as one without this route does, rather than wasn't reached.
    private static func answered(_ error: Error) -> Bool {
        // One out of reach comes as an HTTP failure too, with no status.
        if DashboardTicketBridgeError.isTransient(error) { return false }
        if case DashboardTicketBridgeError.http = error { return true }
        return error is GuestsError
    }

    func set(_ bot: String, _ on: Bool, client: GuestsClient) async {
        guard !working.contains(bot) else { return }
        working.insert(bot)
        changes[bot, default: 0] += 1
        defer {
            working.remove(bot)
            changes[bot, default: 0] += 1
        }
        error = nil
        do {
            settings[bot] = try await client.setLive(bot: bot, enabled: on)
        } catch {
            self.error = GuestsError.message(for: error)
            // A lost answer may still have changed it: the switch shows what the host has now.
            if let read = try? await client.live(bots: [bot]), let now = read[bot] {
                settings[bot] = now
            } else if GuestsError.from(error) == nil {
                self.error = AppLocalization.string("We don't know if this changed. Check your connection, then set it again.", table: .rooms)
            }
        }
    }

    /// Why a bot can't take guests' Live calls now, in the owner's words.
    static func problem(_ setting: GuestLiveSetting) -> String? {
        switch setting.reason {
        case nil: return nil
        case "no_key":
            return AppLocalization.string("Live calls need an OpenAI API key on this Hermes. A ChatGPT plan is for its owner only.", table: .rooms)
        case "other_service":
            return AppLocalization.string("Live calls for guests need OpenAI's own API. This bot's voice uses another service.", table: .rooms)
        case "no_calls":
            return AppLocalization.string("This bot's settings allow 0 API calls a day.", table: .rooms)
        default:
            return AppLocalization.string("Live calls aren't available for this bot.", table: .rooms)
        }
    }
}

/// One switch per bot, for a form's own section.
struct GuestLiveRows: View {
    @ObservedObject var live: GuestLiveSettings
    let client: GuestsClient
    let bots: [GuestBot]
    @State private var asking: GuestBot?

    static func shows(_ bots: [GuestBot], in live: GuestLiveSettings) -> Bool {
        bots.contains { live.settings[$0.id] != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(bots) { bot in
                if let setting = live.settings[bot.id] {
                    Toggle(isOn: Binding(get: { setting.enabled }, set: { on in
                        if on { asking = bot } else { Task { await live.set(bot.id, false, client: client) } }
                    })) {
                        Text(verbatim: bot.name)
                    }
                    .disabled(live.working.contains(bot.id) || (!setting.enabled && !setting.available))
                    .accessibilityIdentifier("guest.live.\(bot.id)")
                    if let problem = GuestLiveSettings.problem(setting) {
                        Text(verbatim: problem).scaledFont(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(verbatim: AppLocalization.string("For every guest of this bot. Calls run on your OpenAI API key.", table: .rooms))
                .scaledFont(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = live.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").scaledFont(.footnote).foregroundStyle(.orange)
            }
        }
        .alert(Text(verbatim: String(format: AppLocalization.string("Let guests make Live calls with %@?", table: .rooms), asking?.name ?? "")),
               isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { bot in
            Button(AppLocalization.string("Turn on")) { Task { await live.set(bot.id, true, client: client) } }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(verbatim: AppLocalization.string("OpenAI bills this Hermes' API key about $0.05 a minute, and the bot's own work costs extra. Conduit sets no time limit; you can set a spending limit in your OpenAI account. This also allows your own calls on the API key.", table: .rooms)
                + "\n\n" + AppLocalization.string("Guests talk to OpenAI. Its terms ask for a parent's or guardian's OK for anyone under 18, and don't allow personal data of children under 13 without its zero data retention.", table: .rooms))
        }
    }
}
