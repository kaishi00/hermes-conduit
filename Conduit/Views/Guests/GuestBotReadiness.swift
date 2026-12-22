import CoreFoundation
import SwiftUI

extension GuestsClient {
    /// Reuse Multiplayer's reader and consent flow, but never fall back to the dashboard
    /// on screen (the invite might belong to a kept connection). The root profile
    /// travels without a query parameter and is returned literally as "default".
    func setup(for bot: String) -> RoomSetupClient {
        RoomSetupClient(dashboardID: dashboardID, profileParameter: setupParameter) { path, method, body in
            guard setupAvailable(), !bot.isEmpty, bot == bot.trimmingCharacters(in: .whitespacesAndNewlines),
                  path == DashboardPath.withProfile(RoomSetupClient.path, profile: bot, parameter: setupParameter),
                  bot == "default" || path != RoomSetupClient.path else { throw HermesError.invalidResponse }
            try Task.checkCancellation()
            var json = try await request(path, method, body, nil)
            try Task.checkCancellation()
            if method == "GET", !setupAvailable() { throw DashboardTicketBridgeError.notReady }
            // Multiplayer's compatibility parser tolerates absent fields and drops malformed
            // blockers. Neither that nor NSNumber's 1-as-true cast may authorize a grant.
            func boolean(_ value: Any?) -> Bool? {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return number.boolValue
            }
            guard let profile = json["profile"] as? String, profile.utf8.elementsEqual(bot.utf8),
                  json["error"] == nil || json["error"] is NSNull || json["error"] as? String == "",
                  boolean(json["ok"]) == true, let ready = boolean(json["ready"]),
                  let server = json["api_server"] as? [String: Any],
                  let enabled = boolean(server["enabled"]), let key = boolean(server["key_set"]),
                  let profileKey = boolean(server["profile_key_set"]), let running = boolean(server["running"]),
                  server["error"] == nil || server["error"] is NSNull || server["error"] is String,
                  let blockers = json["blockers"] as? [[String: Any]],
                  blockers.allSatisfy({ ($0["message"] as? String)?.isEmpty == false })
            else { throw HermesError.invalidResponse }
            // RoomSetupClient still validates the rest of the state (needs, address,
            // ceiling, ok) and renders the same tool choices for a non-ready bot.
            json["ready"] = ready && (json["needs"] as? [String])?.isEmpty == true
                && blockers.isEmpty && enabled && key && profileKey && running
                && (server["error"] as? String ?? "").isEmpty
            return json
        }
    }
}

/// Results are for display only. A grant always starts a fresh read of every affected bot.
@MainActor
final class GuestBotReadiness: ObservableObject {
    enum Status: Equatable { case checking, ready, setup, unavailable }
    @Published private(set) var status: [String: Status] = [:]
    /// The first safe owner-facing blocker message for a bot Set up can't clear.
    @Published private(set) var blockers: [String: String] = [:]
    let client: GuestsClient
    private var generations: [String: UUID] = [:]

    init(client: GuestsClient) { self.client = client }

    func invalidate(_ ids: [String]) {
        for id in ids {
            generations[id] = nil
            status[id] = .unavailable
            blockers[id] = nil
        }
    }

    func ready(_ ids: [String]) -> Bool {
        !ids.isEmpty && client.setupAvailable() && ids.allSatisfy { status[$0] == .ready }
    }

    @discardableResult
    func check(_ ids: [String]) async -> Bool {
        let token = UUID()
        for id in ids {
            generations[id] = token
            status[id] = .checking
            blockers[id] = nil
        }
        for id in ids where generations[id] == token {
            let state = try? await client.setup(for: id).state(profile: id)
            guard generations[id] == token else { continue }
            if let state, !Task.isCancelled {
                blockers[id] = state.ready ? nil : Self.firstBlocker(state)
                status[id] = state.ready ? .ready : .setup
            } else {
                status[id] = .unavailable
                blockers[id] = nil
            }
        }
        return !Task.isCancelled && ids.allSatisfy { generations[$0] == token } && ready(ids)
    }

    /// The first non-empty, bounded blocker message: owner-side wording only,
    /// never part of a guest refusal.
    static func firstBlocker(_ state: RoomSetupState) -> String? {
        for blocker in state.blockers {
            let text = blocker.message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !text.isEmpty { return String(text.prefix(500)) }
        }
        return nil
    }
}

/// A single surface for a new invite, another device and editing grants. Keep
/// actions separate from toggles so a Form row never activates both.
struct GuestBotRows: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var checks: GuestBotReadiness
    let bots: [GuestBot]
    var stale: Set<String> = []
    var selection: Binding<[String]>? = nil
    var remove: ((GuestBot) -> Void)? = nil
    var refreshGuest: (@MainActor () async -> Bool)? = nil
    @State private var settingUp: GuestBot?
    @State private var refresh = UUID()

    private struct Scope: Equatable {
        let ids: [String]
        let stale: [String]
        let available: Bool
        let refresh: UUID
    }

    private var scope: Scope {
        Scope(ids: bots.map(\.id), stale: bots.map(\.id).filter(stale.contains).sorted(),
              available: scenePhase == .active && checks.client.setupAvailable(), refresh: refresh)
    }

    /// Stale bots are known gone: never offer Set up or wait on a setup read for them.
    private var checkIDs: [String] { bots.map(\.id).filter { !stale.contains($0) } }

    private var host: String? {
        guard let id = checks.client.dashboardID else { return nil }
        return appState.savedDashboardRegistry.dashboard(with: id)?.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let host {
                Label(host, systemImage: "server.rack").scaledFont(.footnote).foregroundStyle(.secondary)
            }
            if bots.isEmpty {
                Label(AppLocalization.string("Unavailable"), systemImage: "exclamationmark.triangle")
                    .scaledFont(.footnote)
            }
            ForEach(bots) { bot in
                VStack(alignment: .leading, spacing: 4) {
                    if let selection {
                        Toggle(isOn: Binding(get: { selection.wrappedValue.contains(bot.id) }, set: { on in
                            var ids = selection.wrappedValue.filter { $0 != bot.id }
                            if on { ids.append(bot.id) }
                            selection.wrappedValue = ids
                        })) { title(bot) }
                        .disabled(selection.wrappedValue == [bot.id])
                        .accessibilityIdentifier("guest.bot.\(bot.id)")
                    } else {
                        HStack {
                            title(bot)
                            if let remove, bots.count > 1 {
                                Spacer(minLength: 4)
                                Button(role: .destructive) { remove(bot) } label: {
                                    Image(systemName: "minus.circle.fill").frame(width: 44, height: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(Text(String(format: AppLocalization.string("Remove %@"), bot.name)))
                                .accessibilityIdentifier("share-guest.remove.\(bot.id)")
                            }
                        }
                    }
                    if stale.contains(bot.id) {
                        missingStatus(bot)
                    } else {
                        status(bot, scope.available ? checks.status[bot.id] ?? .checking : .unavailable)
                    }
                }
                Divider()
            }
            Button { refresh = UUID() } label: {
                Label(AppLocalization.string("Check again"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.settings)
            .accessibilityIdentifier("guest.bots.refresh")
        }
        .task(id: scope) {
            let request = scope
            let ids = checkIDs
            guard request.available else {
                checks.invalidate(ids)
                return
            }
            if let refreshGuest, !(await refreshGuest()) { return }
            guard !Task.isCancelled else { return }
            await checks.check(ids)
        }
        .sheet(item: $settingUp, onDismiss: { refresh = UUID() }) { bot in
            NavigationStack {
                SettingsDetailContainer {
                    if let host { Label(host, systemImage: "server.rack") }
                    title(bot)
                    RoomSetupSection(profile: bot.id, profileName: bot.name, guestSetup: checks.client.setup(for: bot.id))
                }
                .navigationTitle(Text(AppLocalization.string("Set up")))
            }
            .environmentObject(appState)
        }
    }

    private func title(_ bot: GuestBot) -> some View {
        VStack(alignment: .leading) {
            // A missing bot shows its own ID; never borrow the roster name of a same-key replacement.
            Text(verbatim: stale.contains(bot.id) ? bot.id : bot.name).scaledFont(.body.weight(.medium))
            if !stale.contains(bot.id), bot.id != bot.name {
                Text(verbatim: bot.id).scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func missingStatus(_ bot: GuestBot) -> some View {
        Label(AppLocalization.string("Missing from this Hermes", table: .rooms), systemImage: "questionmark.circle")
            .scaledFont(.footnote)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityValue(Text(verbatim: bot.id))
            .accessibilityIdentifier("guest.status.\(bot.id)")
    }

    @ViewBuilder
    private func status(_ bot: GuestBot, _ value: GuestBotReadiness.Status) -> some View {
        Group {
            switch value {
            case .checking: Label(AppLocalization.string("Checking…"), systemImage: "clock")
            case .ready: Label(AppLocalization.string("Ready to share", table: .rooms), systemImage: "checkmark.circle")
            case .unavailable: Label(AppLocalization.string("Couldn’t check", table: .rooms), systemImage: "exclamationmark.triangle")
            case .setup: Label(AppLocalization.string("Not ready to share", table: .rooms), systemImage: "wrench")
            }
        }
        .scaledFont(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityValue(Text(verbatim: bot.name))
        .accessibilityIdentifier("guest.status.\(bot.id)")
        if value == .setup {
            if let blocker = checks.blockers[bot.id] {
                Text(verbatim: blocker)
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("guest.blocker.\(bot.id)")
            }
            Button(AppLocalization.string("Set up")) { settingUp = bot }
                .buttonStyle(.settings)
                .accessibilityValue(Text(verbatim: bot.name))
                .accessibilityIdentifier("guest.setup.\(bot.id)")
        }
    }
}
