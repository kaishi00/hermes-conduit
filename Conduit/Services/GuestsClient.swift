import Foundation

/// A guest's mode: Shared sees and adds to the owner's chats with a bot;
/// Private starts their own (notifier guest_records).
enum GuestMode: String, Codable, Equatable, Sendable, CaseIterable {
    case shared, privateChats = "private"
}

/// An invite the owner just made: its URL (the QR code's payload) and when it runs out.
struct GuestInviteMade: Equatable, Sendable {
    let url: String
    let id: String
    let name: String
    let expiresAt: Date
}

/// One of the owner's guests (guest_handlers.guest_row).
struct OwnerGuest: Equatable, Identifiable, Sendable {
    struct Device: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let lastSeen: Date?
    }

    struct Allowed: Equatable, Hashable, Sendable {
        let bot: String
        let pattern: String
    }

    let id: String
    var name: String
    var mode: GuestMode
    var bots: [String]
    /// Bot IDs the host confirmed are no longer on this Hermes (deleted, renamed or
    /// replaced by a different profile). Nil when an older plugin omits `stale_bots`.
    var staleBots: [String]? = nil
    /// Opaque per-grant revision; nil on an older plugin. Sent with bot edits and
    /// device invites so the host can refuse a stale grant.
    var grantRevision: String? = nil
    var capPerDay: Int?
    var commands: Bool
    var devices: [Device]
    var turnsToday: Int
    var turnsThisMonth: Int
    var allowed: [Allowed]
    var revoked: Bool
    /// Live calls this month: seconds, and the most OpenAI bills for them in US dollars (nil: the host doesn't say).
    var callSecondsThisMonth = 0
    var callCostThisMonth: Double?

    var lastSeen: Date? { devices.compactMap(\.lastSeen).max() }
    /// Authoritative stale IDs only; empty when the plugin omitted the field.
    var staleBotIDs: Set<String> { Set(staleBots ?? []) }
    var hasStaleBots: Bool { !(staleBots ?? []).isEmpty }
    var knowsStaleBots: Bool { staleBots != nil }
}

/// Whether a bot takes guests' Live calls, and what keeps one from starting (`no_key`, `other_service`, `no_calls`).
struct GuestLiveSetting: Equatable, Sendable {
    let enabled: Bool
    let available: Bool
    let reason: String?

    init?(_ value: Any?) {
        guard let row = value as? [String: Any], let enabled = row["enabled"] as? Bool, let available = row["available"] as? Bool else { return nil }
        self.enabled = enabled
        self.available = available
        reason = row["reason"] as? String
    }
}

struct GuestsList: Equatable, Sendable {
    let guests: [OwnerGuest]
    let complete: Bool
    /// Private guest chats: left out of the owner's chat lists.
    let privateSessions: Set<String>?
    /// Every row's id, the unreadable ones' too.
    let rowIDs: [String]
    /// Who started each Shared chat a guest did, by chat id.
    var starters: [String: GuestChatStarter] = [:]
}

/// The guest who started a Shared chat, from the plugin's record of it (`shared_sessions`).
struct GuestChatStarter: Equatable, Sendable {
    /// The bot whose chat it is, so an id two bots share labels only the right one.
    let bot: String
    /// Nil once the guest was removed: still a guest's chat, and nobody's name.
    let name: String?
    /// The guest's id, for a rename or a removal to find their chats by.
    var guest: String? = nil
}

/// A guests route's refusal, by the plugin's code (dashboard/api/guests.py).
struct GuestsError: Error, Equatable {
    let code: String

    /// The code from a refusal the dashboard bridge passed on, or nil for any other failure.
    static func from(_ error: Error) -> GuestsError? {
        if let error = error as? GuestsError { return error }
        guard case DashboardTicketBridgeError.http(_, let detail) = error, let data = detail.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = object["code"] as? String else { return nil }
        return GuestsError(code: code)
    }

    /// The owner's words for a failed guests request.
    static func message(for error: Error, guest: String? = nil) -> String {
        guard let refusal = from(error) else { return UserFacingError.message(for: error) }
        switch refusal.code {
        case "too_many_invites":
            return AppLocalization.string("You've made too many invites. Wait for one to be used or to expire.", table: .rooms)
        case "too_many_guests":
            return AppLocalization.string("You have as many guests as one Hermes can keep. Revoke one to add another.", table: .rooms)
        case "mailbox_unavailable", "timed_out":
            return AppLocalization.string("Couldn't reach the mailbox. Try again.", table: .rooms)
        case "run_still_going":
            return String(format: AppLocalization.string("%@'s reply is still stopping. Try again in a moment.", table: .rooms),
                          guest ?? AppLocalization.string("Your guest", table: .rooms))
        case "revoked":
            return AppLocalization.string("This guest is being revoked.", table: .rooms)
        case "unknown_guest":
            return AppLocalization.string("This guest isn't here anymore.", table: .rooms)
        case "unknown_device":
            return AppLocalization.string("This device isn't this guest's anymore.", table: .rooms)
        case "unknown_bot":
            return AppLocalization.string("One of those bots isn't on this Hermes anymore.", table: .rooms)
        case "stale_bot":
            return AppLocalization.string(
                "One of this guest's bots is no longer on this Hermes. Remove or replace it in the guest's settings, then try again.",
                table: .rooms)
        case "grant_changed":
            return AppLocalization.string("Access changed. Review the bots and try again.", table: .rooms)
        case "unavailable":
            return AppLocalization.string("Couldn’t check", table: .rooms)
        case "bot_not_ready":
            return AppLocalization.string(
                "A bot here isn't set up for sharing yet. Open Settings > Multiplayer, pick it and tap Set up, then share again.",
                table: .rooms)
        default:
            return AppLocalization.string("Hermes couldn't change this guest. Try again.", table: .rooms)
        }
    }
}

/// The owner's guests, over the plugin's `/guests` routes (notifier#1751),
/// shaped like RoomLinksClient.
struct GuestsClient {
    static let capability = "guests"
    static let path = "/api/plugins/conduit_push/guests"
    /// Past the plugin's own 50 s for an invite, a revoke or a device removal (they wait on the mailbox).
    static let mailboxTimeoutMilliseconds = 55_000

    typealias Request = RoomLinksClient.Request

    var dashboardID: UUID?
    let request: Request

    /// A restart replaces the kept connection. Pin each operation, not the lifetime of the sheet.
    init(dashboardID: UUID, setupParameter: String, currentBridge: @escaping @MainActor () -> DashboardTicketBridge?) {
        self.init(dashboardID: dashboardID, setupParameter: setupParameter, setupAvailable: { currentBridge() != nil }) {
            path, method, body, timeout in
            guard let bridge = currentBridge() else { throw DashboardTicketBridgeError.notReady }
            let reply = try await bridge.requestJSON(path: path, method: method, body: body,
                                                      timeoutMilliseconds: timeout ?? GuestsClient.mailboxTimeoutMilliseconds)
            // An acknowledged setup POST can itself disconnect the gateway. It is
            // not evidence of readiness; only a fresh GET on the current bridge is.
            if method == "GET", currentBridge() !== bridge { throw DashboardTicketBridgeError.notReady }
            return reply
        }
    }

    // Room setup uses this same dashboard's transport, including kept dashboards.
    let setupParameter: String
    let setupAvailable: @MainActor () -> Bool

    init(dashboardID: UUID? = nil, setupParameter: String = "profile",
         setupAvailable: @escaping @MainActor () -> Bool = { true }, request: @escaping Request) {
        self.dashboardID = dashboardID
        self.setupParameter = setupParameter
        self.setupAvailable = setupAvailable
        self.request = request
    }

    /// A new guest's invite, or with `guestID` another device's for that guest. `owner` is who the guest sees it's from.
    func invite(name: String, mode: GuestMode, bots: [String], guestID: String? = nil, owner: String?,
                grantRevision: String? = nil) async throws -> GuestInviteMade {
        var body: [String: Any] = ["name": name, "mode": mode.rawValue, "bots": bots]
        if let guestID {
            body["guest_id"] = guestID
            if let grantRevision, !grantRevision.isEmpty { body["grant_revision"] = grantRevision }
        }
        if let owner, !owner.isEmpty { body["owner"] = owner }
        let response = try await call("\(Self.path)/invites", "POST", body, Self.mailboxTimeoutMilliseconds)
        guard let url = response["url"] as? String, GuestInvite.prefixes.contains(where: url.hasPrefix),
              let invite = response["invite"] as? [String: Any], let id = invite["id"] as? String,
              let expires = invite["expires_at"] as? NSNumber else { throw HermesError.invalidResponse }
        // The tappable https link where the plugin sends one (`link`), else the conduit:// one.
        let link = (response["link"] as? String).flatMap { $0.hasPrefix(GuestInvite.webPrefix) ? $0 : nil } ?? url
        return GuestInviteMade(url: link, id: id, name: invite["name"] as? String ?? name,
                               expiresAt: Date(timeIntervalSince1970: expires.doubleValue))
    }

    func list(requireCompleteGuests: Bool = true) async throws -> GuestsList {
        let response = try await call(Self.path, "GET", nil, nil)
        guard let rows = response["guests"] as? [[String: Any]] else { throw HermesError.invalidResponse }
        // A dropped row would look like a confirmed removal during conflict recovery.
        let guests = rows.compactMap(Self.guest)
        guard !requireCompleteGuests || guests.count == rows.count else { throw HermesError.invalidResponse }
        return GuestsList(guests: guests, complete: guests.count == rows.count,
                          privateSessions: (response["private_sessions"] as? [String]).map { Set($0) },
                          rowIDs: rows.compactMap { $0["id"] as? String },
                          starters: Self.starters(response))
    }

    /// Who started each Shared chat a guest did, by chat id. None from a plugin that doesn't say.
    static func starters(_ response: [String: Any]) -> [String: GuestChatStarter] {
        var starters: [String: GuestChatStarter] = [:]
        for row in response["shared_sessions"] as? [[String: Any]] ?? [] {
            guard let id = row["id"] as? String, !id.isEmpty, let bot = row["bot"] as? String else { continue }
            starters[id] = GuestChatStarter(bot: bot, name: (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                            guest: row["guest"] as? String)
        }
        return starters
    }

    /// One PATCH: only the fields given change. `capPerDay` `.some(nil)` turns the daily limit off.
    /// A PATCH with `bots` also carries `grantRevision` when the host gave one.
    func update(_ id: String, name: String? = nil, mode: GuestMode? = nil, bots: [String]? = nil,
                grantRevision: String? = nil, capPerDay: Int?? = nil, commands: Bool? = nil) async throws -> OwnerGuest {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let mode { body["mode"] = mode.rawValue }
        if let bots {
            body["bots"] = bots
            if let grantRevision, !grantRevision.isEmpty { body["grant_revision"] = grantRevision }
        }
        if let capPerDay { body["cap_per_day"] = capPerDay.map { $0 as Any } ?? NSNull() }
        if let commands { body["commands"] = commands }
        let response = try await call("\(Self.path)/\(try Self.segment(id))", "PATCH", body, nil)
        guard let row = response["guest"] as? [String: Any], let guest = Self.guest(row) else { throw HermesError.invalidResponse }
        return guest
    }

    /// Each bot's Live calls setting; nil on a plugin without them.
    func live(bots: [String]) async throws -> [String: GuestLiveSetting]? {
        guard !bots.isEmpty, let joined = DashboardPath.encodedQueryComponent(bots.joined(separator: ",")) else { return [:] }
        let response = try await call("\(Self.path)/live?bots=\(joined)", "GET", nil, nil)
        return (response["bots"] as? [String: Any])?.compactMapValues { GuestLiveSetting($0) }
    }

    func setLive(bot: String, enabled: Bool) async throws -> GuestLiveSetting {
        let response = try await call("\(Self.path)/live", "POST", ["bot": bot, "enabled": enabled], nil)
        guard let setting = GuestLiveSetting(response) else { throw HermesError.invalidResponse }
        return setting
    }

    func clearAllowed(_ id: String, bot: String, pattern: String) async throws -> OwnerGuest {
        guard let bot = DashboardPath.encodedQueryComponent(bot), let pattern = DashboardPath.encodedQueryComponent(pattern) else {
            throw HermesError.invalidResponse
        }
        let response = try await call("\(Self.path)/\(try Self.segment(id))/allowed?bot=\(bot)&pattern=\(pattern)", "DELETE", nil, nil)
        guard let row = response["guest"] as? [String: Any], let guest = Self.guest(row) else { throw HermesError.invalidResponse }
        return guest
    }

    func revoke(_ id: String, deletePrivateChats: Bool) async throws {
        let response = try await call("\(Self.path)/\(try Self.segment(id))?delete_chats=\(deletePrivateChats ? 1 : 0)", "DELETE", nil,
                                      Self.mailboxTimeoutMilliseconds)
        guard response["ok"] as? Bool == true else { throw HermesError.invalidResponse }
    }

    func removeDevice(guest: String, device: String) async throws {
        let response = try await call("\(Self.path)/\(try Self.segment(guest))/devices/\(try Self.segment(device))", "DELETE", nil,
                                      Self.mailboxTimeoutMilliseconds)
        guard response["ok"] as? Bool == true else { throw HermesError.invalidResponse }
    }

    static func isPrivate(_ session: SessionSummary, in hidden: Set<String>) -> Bool {
        hidden.contains(session.id) || session.storedSessionId.map(hidden.contains) == true
            || session.alternateIds.contains(where: hidden.contains) || session.lineageRootId.map(hidden.contains) == true
    }

    // MARK: - Helpers

    private func call(_ path: String, _ method: String, _ body: [String: Any]?, _ timeout: Int?) async throws -> [String: Any] {
        do {
            return try await request(path, method, body, timeout)
        } catch {
            throw GuestsError.from(error) ?? error
        }
    }

    /// Guest and device ids are base64url-ish: anything else never goes in a path.
    private static func segment(_ id: String) throws -> String {
        guard RoomEnvelope.matches(id, "^[A-Za-z0-9_-]{1,64}$") else { throw HermesError.invalidResponse }
        return id
    }

    static func guest(_ row: [String: Any]) -> OwnerGuest? {
        guard let id = row["id"] as? String, let name = row["name"] as? String,
              let mode = (row["mode"] as? String).flatMap(GuestMode.init(rawValue:)) else { return nil }
        let devices = (row["devices"] as? [[String: Any]] ?? []).compactMap { device -> OwnerGuest.Device? in
            guard let id = device["id"] as? String else { return nil }
            let seen = (device["last_seen"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return OwnerGuest.Device(id: id, name: device["name"] as? String ?? "", lastSeen: seen)
        }
        let usage = row["usage"] as? [String: Any]
        let today = (usage?["today"] as? [String: Any])?["turns"] as? Int ?? 0
        let month = (usage?["month"] as? [String: Any])?["turns"] as? Int ?? 0
        let allowed = (row["allowed"] as? [[String: Any]] ?? []).compactMap { entry -> OwnerGuest.Allowed? in
            guard let bot = entry["bot"] as? String, let pattern = entry["pattern"] as? String else { return nil }
            return OwnerGuest.Allowed(bot: bot, pattern: pattern)
        }
        let bots = row["bots"] as? [String] ?? []
        // Present and string-shaped is authoritative, including an empty list. A missing
        // field means an older plugin; a malformed one is not evidence of deletion.
        var staleBots: [String]? = nil
        if let raw = row["stale_bots"] as? [String] {
            var seen = Set<String>()
            staleBots = raw.filter { bots.contains($0) && seen.insert($0).inserted }
        }
        var grantRevision: String? = nil
        if let revision = row["grant_revision"] as? String, !revision.isEmpty { grantRevision = revision }
        var guest = OwnerGuest(id: id, name: name, mode: mode, bots: bots, staleBots: staleBots, grantRevision: grantRevision,
                          capPerDay: row["cap_per_day"] as? Int,
                          commands: row["commands"] as? Bool ?? false, devices: devices, turnsToday: today, turnsThisMonth: month,
                          allowed: allowed, revoked: row["revoked"] as? Bool ?? false)
        let monthly = usage?["month"] as? [String: Any]
        guest.callSecondsThisMonth = max(0, (monthly?["call_seconds"] as? NSNumber)?.intValue ?? 0)
        guest.callCostThisMonth = (monthly?["call_cost_usd"] as? NSNumber).map { max(0, $0.doubleValue) }
        return guest
    }
}

extension AppState {
    /// Whether the host's plugin keeps guests (notifier#1771): Share with a guest and Multiplayer > Guests.
    var canShareWithGuests: Bool {
        notifierPlugin.reports(GuestsClient.capability)
    }

    /// A Private guest's chat: theirs, so the owner's Chats list leaves it out (design: Private guests).
    func isGuestPrivateRow(_ session: SessionSummary) -> Bool {
        guard let dashboard = activeDashboardID, let hidden = guestPrivateSessions[dashboard], !hidden.isEmpty else { return false }
        return GuestsClient.isPrivate(session, in: hidden)
    }

    /// Archived, as shown: a Private guest's chat is theirs, archived or not.
    var shownArchivedSessions: [SessionSummary] {
        archivedSessions.filter { !isGuestPrivateRow($0) }
    }

    /// The chats a project's row speaks for (its search match, its working count): never a Private guest's.
    func shownPreviews(of project: ProjectSummary) -> [SessionSummary] {
        project.previewSessions.filter { !isGuestPrivateRow($0) }
    }

    /// How many chats a project has, or nil with Private guests' chats on the dashboard: Hermes' number
    /// counts theirs, and the few chats its row lists can't say how many.
    func shownChatCount(of project: ProjectSummary) -> Int? {
        activeGuestPrivateSessions.isEmpty ? project.sessionCount : nil
    }

    /// The Private guests' chats on the dashboard on screen.
    var activeGuestPrivateSessions: Set<String> {
        activeDashboardID.flatMap { guestPrivateSessions[$0] } ?? []
    }

    /// Content search hits outside a Private guest's chats, on the dashboard each was found on.
    func withoutGuestPrivateHits(_ hits: [SessionContentSearchHit]) -> [SessionContentSearchHit] {
        hits.filter { hit in
            guard let dashboard = hit.dashboardID ?? activeDashboardID, let hidden = guestPrivateSessions[dashboard] else { return true }
            return hidden.isDisjoint(with: hit.identities)
        }
    }

    /// Settings and Chats read the same exclusions. Order by request start, not response arrival.
    func beginGuestPrivateRead(on id: UUID?) -> (dashboard: UUID, generation: Int)? {
        guard let dashboard = id, dashboard == activeDashboardID else { return nil }
        let generation = (guestPrivateReadGeneration[dashboard] ?? 0) + 1
        guestPrivateReadGeneration[dashboard] = generation
        return (dashboard, generation)
    }

    func acceptGuestPrivateSessions(_ ids: Set<String>, starters: [String: GuestChatStarter] = [:],
                                    for read: (dashboard: UUID, generation: Int)) {
        guard activeDashboardID == read.dashboard else { return }
        applyGuestPrivateSessions(ids, starters: starters, dashboard: read.dashboard, generation: read.generation)
    }

    /// The caller checks the active dashboard or kept bridge before publishing.
    func applyGuestPrivateSessions(_ ids: Set<String>, starters: [String: GuestChatStarter] = [:], dashboard: UUID, generation: Int) {
        guard generation > (guestPrivateAppliedGeneration[dashboard] ?? 0) else { return }
        guestPrivateAppliedGeneration[dashboard] = generation
        guestPrivateSessions[dashboard] = ids
        if generation > (guestStarterEditGeneration[dashboard] ?? 0) { guestChatStarters[dashboard] = starters }
    }

    /// A guest's new name, or nil once they were removed, on the chats they started: the host confirmed it,
    /// so the rows follow without waiting for the next read. A rename answered after the removal changes nothing.
    func renameGuestStarter(_ guest: String, to name: String?, on dashboard: UUID) {
        guestStarterEditGeneration[dashboard] = guestPrivateReadGeneration[dashboard]
        guestChatStarters[dashboard] = guestChatStarters[dashboard]?.mapValues { starter in
            starter.guest == guest && (name == nil || starter.name != nil) ? GuestChatStarter(bot: starter.bot, name: name, guest: guest) : starter
        }
    }

    /// "Mei started this" for a Shared chat a guest started, "A guest started this" once that guest was removed.
    /// Nil for every other chat, one Conduit hasn't heard about included: nothing else says who started it.
    func guestStarterLine(for session: SessionSummary) -> String? {
        guestStarterLine(ids: [session.id, session.storedSessionId, session.lineageRootId].compactMap { $0 } + session.alternateIds,
                         bot: session.profile ?? (session.combinedDashboardID == nil ? activeProfile : nil),
                         dashboard: session.combinedDashboardID)
    }

    /// An older row's second line: who started it ahead of what it says anyway. Nil for the model alone.
    func guestStarterDetail(for session: SessionSummary) -> String? {
        let detail = voiceSessionDetail(for: session)
        guard let starter = guestStarterLine(for: session) else { return detail }
        return [starter, detail ?? session.model].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The same for a chat only the search found.
    func guestStarterLine(for hit: SessionContentSearchHit) -> String? {
        guestStarterLine(ids: [hit.sessionID] + hit.identities.filter { $0 != hit.sessionID },
                         bot: hit.profile ?? (hit.dashboardID == nil ? activeProfile : nil), dashboard: hit.dashboardID)
    }

    private func guestStarterLine(ids: [String], bot: String?, dashboard: UUID?) -> String? {
        guard let dashboard = dashboard ?? activeDashboardID, let starters = guestChatStarters[dashboard], !starters.isEmpty,
              guestPrivateSessions[dashboard]?.isDisjoint(with: ids) ?? true,
              let bot, let starter = ids.lazy.compactMap({ starters[$0] }).first(where: { Self.profilesMatch(bot, $0.bot) })
        else { return nil }
        guard let name = starter.name else { return AppLocalization.string("A guest started this", table: .rooms) }
        return String(format: AppLocalization.string("%@ started this", table: .rooms), name)
    }

    func refreshGuestPrivateSessions() async {
        guard canShareWithGuests else { return }
        _ = await readGuestExclusions(using: guestsClient)
    }

    /// True only when this request or a newer one supplied the exclusions. A cached
    /// Settings result predating a newly fetched catalog cannot authorize publication.
    func readGuestExclusions(using client: GuestsClient) async -> Bool {
        guard let read = beginGuestPrivateRead(on: client.dashboardID) else { return false }
        if let list = try? await client.list(requireCompleteGuests: false), let ids = list.privateSessions {
            acceptGuestPrivateSessions(ids, starters: list.starters, for: read)
        }
        return activeDashboardID == read.dashboard && (guestPrivateAppliedGeneration[read.dashboard] ?? 0) >= read.generation
    }

    /// With a chat list read: a Private guest's new chat leaves the list without waiting for a
    /// reconnect. At most every 10 s per dashboard.
    func refreshGuestPrivateSessionsWithList(now: Date = Date()) {
        guard canShareWithGuests, let dashboard = activeDashboardID else { return }
        if let last = guestPrivateReadAt[dashboard], now.timeIntervalSince(last) < 10 { return }
        guestPrivateReadAt[dashboard] = now
        Task { await refreshGuestPrivateSessions() }
    }

    /// Requests stay with the dashboard they were made for.
    var guestsClient: GuestsClient {
        let dashboard = activeDashboardID
        let parameter = notifierPlugin.roomDashboardProfileParameter
        return GuestsClient(dashboardID: dashboard, setupParameter: parameter, setupAvailable: { [weak self] in
            guard let self, let dashboard, self.activeDashboardID == dashboard else { return false }
            return self.isConnected && self.dashboardTicketBridge != nil && self.canSetUpRooms && self.canShareWithGuests
                && self.notifierPlugin.roomDashboardProfileParameter == parameter
        }) { [weak self] path, method, body, timeout in
            guard let self, self.activeDashboardID == dashboard else { throw DashboardTicketBridgeError.notReady }
            let bridge = self.dashboardTicketBridge
            let reply = try await self.roomRouteJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
            if method == "GET", path.hasPrefix(RoomSetupClient.path) {
                guard self.activeDashboardID == dashboard, self.dashboardTicketBridge === bridge else {
                    throw DashboardTicketBridgeError.notReady
                }
            }
            return reply
        }
    }
}
