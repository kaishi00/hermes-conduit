import CryptoKit
import Foundation
import os

/// A bot's screen (Hermes' Bot Screen): the headless desktop on the Hermes
/// host that the bot's `computer_use` and headed browser act on, one per
/// bot (profile), shared by every chat of the bot, its workstreams too.
/// Conduit watches it, takes over (a sign-in, 2FA, a CAPTCHA) and hands back,
/// through Hermes' `display.*` methods on the app's own socket and the
/// screen's RFB stream on `/api/display/ws`, which the viewer page draws
/// (Conduit/Resources/BotScreen/BotScreenViewer.html, noVNC).
///
/// Hermes runs it on Linux hosts only; elsewhere `display.status` says
/// `supported: false` and Conduit offers nothing (Eric 2026-11-05: no
/// option at all on a host that can't have it).
struct BotScreenLease: Equatable {
    /// "agent" (the bot has control) or "human" (a person took over).
    let holder: String
    /// The first 12 hex characters of sha256 of the holder's viewer id: a
    /// viewer recognises itself without the id ever leaving the gateway.
    let viewerHash: String?
    let epoch: Int

    init(_ object: [String: AnyCodable]?) {
        holder = object?["holder"]?.stringValue ?? "agent"
        viewerHash = object?["viewer_hash"]?.stringValue
        epoch = object?["epoch"]?.intValue ?? 0
    }

    var isHuman: Bool { holder == "human" }

    func isHeld(byViewerHash hash: String?) -> Bool {
        guard isHuman, let hash, let viewerHash else { return false }
        return viewerHash == hash
    }

    /// `viewer_hash` as Hermes writes it for a viewer id.
    static func hash(ofViewer id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).lowercased()
    }
}

struct BotScreenStatus: Equatable {
    struct ImageSwitch: Equatable {
        let current: String
        let target: String
    }

    let profile: String
    /// A host that can have a screen (Linux).
    let isSupported: Bool
    let isInstalled: Bool
    let missing: [String]
    let isRunning: Bool
    let geometry: String
    /// The command that installs the packages, as typed on the host.
    let installCommand: String?
    /// Why a start would be refused now (low memory); shown in place of Start.
    let blocker: String?
    let imageSwitch: ImageSwitch?
    private(set) var lease: BotScreenLease
    /// Hermes' key for the profile's home, which its events carry.
    let profileKey: String

    init?(_ object: [String: AnyCodable]) {
        guard let supported = object["supported"]?.boolValue else { return nil }
        profile = object["profile"]?.stringValue ?? ""
        isSupported = supported
        isInstalled = object["installed"]?.boolValue ?? false
        missing = object["missing"]?.arrayValue?.compactMap(\.stringValue) ?? []
        isRunning = object["running"]?.boolValue ?? false
        geometry = object["geometry"]?.stringValue ?? ""
        installCommand = (object["install_command"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        blocker = (object["blocker"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        if let image = object["image_switch"]?.objectValue, let target = image["target_image"]?.stringValue {
            imageSwitch = ImageSwitch(current: image["current_image"]?.stringValue ?? "", target: target)
        } else {
            imageSwitch = nil
        }
        lease = BotScreenLease(object["lease"]?.objectValue)
        profileKey = object["profile_key"]?.stringValue ?? ""
    }

    /// The screen's size, for the viewer's frame; 16:10 when unknown.
    var aspectRatio: CGFloat {
        let parts = geometry.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return 1.6 }
        return CGFloat(parts[0] / parts[1])
    }

    func replacingLease(_ lease: BotScreenLease) -> BotScreenStatus {
        var copy = self
        copy.lease = lease
        return copy
    }
}

/// Who drives a bot's screen as the plugin keeps it (screen_lock): the chat
/// holding it now, apart from the one that used it last (Eric 2026-11-05).
struct BotScreenUse: Equatable {
    struct Entry: Equatable {
        let sessionID: String
        /// "workstream", "bot_chat" or "chat".
        let kind: String
        let ref: String
        let title: String
        let label: String
        let at: Date?

        /// Whether this is the chat with these ids (the one the sheet
        /// opened from).
        func isChat(in ids: Set<String>) -> Bool { ids.contains(sessionID) }
    }

    let controlling: Entry?
    let last: Entry?
    let waitingRefs: [String]

    init?(_ object: [String: Any]?) {
        guard let object else { return nil }
        controlling = Self.entry(object["controlling"])
        last = Self.entry(object["last"])
        waitingRefs = (object["waiting"] as? [[String: Any]] ?? []).compactMap {
            let ref = $0["ref"] as? String ?? ""
            return ref.isEmpty ? nil : ref
        }
    }

    private static func entry(_ value: Any?) -> Entry? {
        guard let row = value as? [String: Any], let id = row["session_id"] as? String, !id.isEmpty else { return nil }
        let at = ((row["at"] ?? row["since"]) as? NSNumber)?.doubleValue
        return Entry(sessionID: id, kind: row["kind"] as? String ?? "chat", ref: row["ref"] as? String ?? "",
                     title: row["title"] as? String ?? "", label: row["label"] as? String ?? "",
                     at: at.map { Date(timeIntervalSince1970: $0) })
    }

    /// The line saying which chat drives the screen now: "This chat" when
    /// it's the chat the sheet opened from, else that chat by name.
    static func controllingLine(_ entry: Entry, openChat: Set<String> = []) -> String {
        entry.isChat(in: openChat)
            ? AppLocalization.string("This chat is using the screen", table: .bots)
            : AppLocalization.string("\(name(of: entry, openChat: openChat)) is using the screen", table: .bots)
    }

    /// Which bot's screen a chat's menu opens, or nil for none: a Bot
    /// Chat's or a workstream's bot, else the profile an ordinary chat runs
    /// under, its row's or the active one (issue 2132). Never a room's (its
    /// bots may be another host's), a saved copy's (no host to ask) or no
    /// chat at all.
    static func menuProfile(inRoom: Bool, botChatProfile: String?, workstreamProfile: String?,
                            savedCopy: Bool, sessionID: String?, rowProfile: String?,
                            activeProfile: String) -> String? {
        guard !inRoom else { return nil }
        if let profile = botChatProfile ?? workstreamProfile { return profile }
        guard !savedCopy, let sessionID, !sessionID.isEmpty else { return nil }
        if let rowProfile, !rowProfile.isEmpty { return rowProfile }
        return activeProfile
    }

    /// How a chat holding the screen is named here: "this chat" when it's
    /// the chat the sheet opened from, else its ref, the Bot Chat, or its
    /// title.
    static func name(of entry: Entry, openChat: Set<String> = []) -> String {
        if entry.isChat(in: openChat) { return AppLocalization.string("this chat", table: .bots) }
        switch entry.kind {
        case "workstream" where !entry.ref.isEmpty: return entry.ref
        case "bot_chat": return AppLocalization.string("the Bot Chat", table: .bots)
        default: return entry.title.isEmpty ? AppLocalization.string("another chat", table: .bots) : entry.title
        }
    }
}

/// The keys the screen's type bar sends besides text, as X keysyms.
enum BotScreenKey: String, CaseIterable, Identifiable {
    case enter, tab, backspace, escape

    var id: String { rawValue }

    var keysym: Int {
        switch self {
        case .enter: return 0xFF0D
        case .tab: return 0xFF09
        case .backspace: return 0xFF08
        case .escape: return 0xFF1B
        }
    }

    /// The keysym for one character typed on the screen: Latin-1 as itself,
    /// the rest as Unicode keysyms (0x01000000 + code point), a line break
    /// as Return.
    static func keysym(for scalar: Unicode.Scalar) -> Int {
        if scalar == "\n" || scalar == "\r" { return BotScreenKey.enter.keysym }
        if scalar == "\t" { return BotScreenKey.tab.keysym }
        let value = Int(scalar.value)
        if (0x20...0x7E).contains(value) || (0xA0...0xFF).contains(value) { return value }
        return 0x0100_0000 + value
    }
}

/// One bot's screen as a view shows it: status, the live stream, the lease
/// and the install. The page draws; this owns the socket.
@MainActor
final class BotScreenModel: ObservableObject {
    enum Stream: Equatable {
        case idle, connecting, live
        case lost(String)
    }

    enum Availability: Equatable {
        case loading
        /// The host can't have a screen, or its Hermes has no `display.*`.
        case unsupported
        case available
        case failed(String)
    }

    let profile: String
    /// What its hand-back state and viewer id are kept under: the profile,
    /// with the dashboard for another combined dashboard's bot, so a far
    /// bot's owed hand back never goes through, or is cleared by, a
    /// same-named bot's screen on the dashboard on screen.
    let stateKey: String
    @Published private(set) var availability: Availability = .loading
    @Published private(set) var status: BotScreenStatus?
    @Published private(set) var stream: Stream = .idle
    @Published private(set) var isBusy = false
    @Published var errorText: String?
    @Published private(set) var installLog: [String] = []
    @Published private(set) var isInstalling = false
    /// The open sudo request of an install of this screen, started here or elsewhere.
    @Published private(set) var sudoRequestID: String?
    @Published private(set) var viewerHash: String?

    /// The page's end of the stream (BotScreenWebView): the sheet's or the
    /// full screen's, whichever was ready last (`pageReady`).
    weak var page: BotScreenPage?

    private weak var client: HermesClient?
    private var viewerID: String?
    private var pendingSudo: (id: String, profileKey: String)?
    /// Counts the installs that ended, so a late answer to one can't say it's still going.
    private var installsEnded = 0
    private var socket: (any HermesWebSocket)?
    private var transport: (any HermesWebSocketTransport)?
    private var receiveTask: Task<Void, Never>?
    nonisolated(unsafe) private var followUpTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var attachGeneration = 0
    /// Bumped when the sheet closes or the app goes to the background: a
    /// takeover answered after that is handed straight back.
    private var leaveGeneration = 0
    /// In the background since `backgrounded()`: nothing watches the screen
    /// (WebKit pauses the page), so no stream opens until `foregrounded()`
    /// (issue 1870). A bot's own `display.status` would otherwise dial one
    /// whose handshake never runs and leave the sheet on a lost stream.
    private(set) var isAway = false
    private var rapidEvictions = 0
    private var dialedAt = Date.distantPast
    private let logger = Logger(subsystem: "com.milim.relay", category: "BotScreen")

    static let controlTakenCode = 4000
    static let maxRapidEvictions = 3
    static let maxLogLines = 400

    /// The viewer id each bot's screen was last watched with, kept past the
    /// sheet: a reconnect starts the sheet over, and the user's own hold is
    /// still theirs on the new connection.
    static var viewerIDs: [String: String] = [:]

    /// A hand back owed per bot (its viewer id): the sheet closed or the
    /// app went to the background while the user held the screen, and the
    /// release hasn't gone through yet. Tried again a few times, then on
    /// the bot's next status read, so Hermes doesn't keep the hold until
    /// its idle expiry.
    static var owedReleases: [String: String] = [:]
    /// Hand backs on their way per bot (a send or its retries running), so
    /// a close or backgrounding while one is in flight sends no second one,
    /// and one whose retries gave up is sent again.
    static var releasesInFlight: [String: Int] = [:]
    static func releaseInFlight(_ profile: String) -> Bool { (releasesInFlight[profile] ?? 0) > 0 }
    static func beginRelease(_ profile: String) { releasesInFlight[profile, default: 0] += 1 }
    static func endRelease(_ profile: String) {
        let left = (releasesInFlight[profile] ?? 1) - 1
        releasesInFlight[profile] = left > 0 ? left : nil
    }
    /// Sends the owed hand back in the background, counted in flight from now.
    /// `key` names the bot's hand-back state (`stateKey`): its profile, with
    /// another combined dashboard's id for a far bot; the profile by default.
    static func spawnOwedRelease(profile: String, client: HermesClient, key: String? = nil,
                                 then answered: (@MainActor ([String: AnyCodable]) -> Void)? = nil) {
        let key = key ?? profile
        beginRelease(key)
        Task {
            defer { endRelease(key) }
            if let answer = await sendOwedRelease(profile: profile, client: client, key: key) { answered?(answer) }
        }
    }
    static let releaseRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(9)]
    /// JSON-RPC's internal error: Hermes failed, not refused, so a hand back is tried again.
    static let internalErrorCode = -32603

    /// Whether this model talks over `client` (a reconnect replaces it).
    func uses(_ client: HermesClient?) -> Bool { self.client === client }

    init(profile: String, client: HermesClient?, dashboardID: UUID? = nil) {
        self.profile = profile
        self.client = client
        stateKey = dashboardID.map { "\(profile)\u{1F}\($0.uuidString)" } ?? profile
        viewerID = Self.viewerIDs[stateKey]
        viewerHash = viewerID.map(BotScreenLease.hash(ofViewer:))
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .hermesDisplayEvent, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?["type"] as? String ?? ""
            let payload = note.userInfo?["payload"] as? [String: AnyCodable] ?? [:]
            let sender = note.object as AnyObject?
            MainActor.assumeIsolated { self?.receive(type: type, payload: payload, from: sender) }
        })
        observers.append(center.addObserver(forName: .hermesDisplaySudo, object: nil, queue: .main) { [weak self] note in
            let id = note.userInfo?["request_id"] as? String ?? ""
            let key = note.userInfo?["profile_key"] as? String ?? ""
            let sender = note.object as AnyObject?
            MainActor.assumeIsolated { self?.receiveSudo(id: id, profileKey: key, from: sender) }
        })
        observers.append(center.addObserver(forName: .hermesDisplaySudoCancelled, object: nil, queue: .main) { [weak self] note in
            let id = note.userInfo?["request_id"] as? String ?? ""
            MainActor.assumeIsolated {
                if self?.sudoRequestID == id { self?.sudoRequestID = nil }
                if self?.pendingSudo?.id == id { self?.pendingSudo = nil }
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        receiveTask?.cancel()
        followUpTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        transport?.invalidate()
    }

    /// The person holds the screen from this view.
    var iHold: Bool { status?.lease.isHeld(byViewerHash: viewerHash) ?? false }

    /// Someone else (another device or window) took over.
    var someoneElseHolds: Bool { (status?.lease.isHuman ?? false) && !iHold }

    // MARK: Reads and actions

    func load() async {
        guard let client else {
            availability = .failed(AppLocalization.string("Not connected to Hermes.", table: .bots))
            return
        }
        // A hand back that didn't go through when the sheet last closed goes
        // first, so the sheet doesn't open on the user still in control.
        if Self.owedReleases[stateKey] != nil {
            if let answer = await Self.sendOwedRelease(profile: profile, client: client, key: stateKey, delays: []) {
                applyLease(BotScreenLease(answer["lease"]?.objectValue))
            }
        }
        do {
            guard !Task.isCancelled else { return }
            let answer = try await client.display("display.status", profile: profile)
            guard !Task.isCancelled else { return }
            guard let next = BotScreenStatus(answer) else {
                availability = .unsupported
                return
            }
            apply(next)
            availability = next.isSupported ? .available : .unsupported
            // Read fine again: an earlier action's error is over, unless one is still going.
            if !isBusy, !isInstalling { errorText = nil }
            if next.isRunning, stream == .idle { await attach() }
        } catch is CancellationError {
            return
        } catch let error as RpcError where error.code == HermesClient.methodNotFoundCode {
            availability = .unsupported
        } catch {
            availability = .failed(error.localizedDescription)
        }
    }

    func start() async {
        await perform { client in
            let answer = try await client.display("display.start", profile: self.profile, timeout: 60)
            if let next = BotScreenStatus(answer) { self.apply(next) }
            if self.status?.isRunning == true { await self.attach() }
        }
    }

    func stop() async {
        await perform { client in
            // Detached once Hermes says it stopped: a failed stop keeps the live screen.
            let answer = try await client.display("display.stop", profile: self.profile)
            self.detach()
            if let next = BotScreenStatus(answer) { self.apply(next) }
        }
    }

    func install() async {
        guard let client else {
            errorText = AppLocalization.string("Not connected to Hermes.", table: .bots)
            return
        }
        installLog = []
        errorText = nil
        isBusy = true
        defer { isBusy = false }
        let ended = installsEnded
        do {
            // A long install may answer late; its log and its end come as events.
            let answer = try await client.display("display.install", profile: profile, timeout: 900)
            // It may have finished before its own answer came back: what its
            // end said stands.
            if installsEnded == ended { isInstalling = answer["started"]?.boolValue ?? false }
        } catch {
            guard installsEnded == ended, !isInstalling else { return }
            errorText = error.localizedDescription
            logger.notice("Bot Screen install failed: \(LogRedaction.message(error), privacy: .public)")
        }
    }

    /// Leaves an ended install's log for the screen's own view.
    func continueAfterInstall() async {
        installLog = []
        errorText = nil
        await load()
    }

    func answerSudo(_ password: String) async {
        guard let id = sudoRequestID, let client else { return }
        sudoRequestID = nil
        do {
            try await client.respondToDisplaySudo(requestId: id, password: password)
        } catch {
            // Asked again: the field comes back for another try, unless a
            // newer ask or the install's end came in meanwhile.
            // Never one Hermes cancelled meanwhile.
            if sudoRequestID == nil, isInstalling, client.pendingDisplaySudo[id] != nil { sudoRequestID = id }
            errorText = error.localizedDescription
        }
    }

    func switchImage(approve: Bool) async {
        await perform { client in
            let answer = try await client.display("display.switchSandboxImage", profile: self.profile,
                                                  params: ["approve": approve])
            if let next = BotScreenStatus(answer) { self.apply(next) }
        }
    }

    /// Take over: the person's keyboard and pointer drive the screen; the
    /// bot's screen tools are refused until they hand back.
    func takeOver() async {
        guard let viewerID else { return }
        // Taking over again cancels a hand back still owed from before.
        Self.owedReleases[stateKey] = nil
        let leave = leaveGeneration
        await perform { client in
            let answer = try await client.display("display.lease.acquire", profile: self.profile,
                                                  params: ["viewer_id": viewerID, "reason": "Conduit"])
            guard leave == self.leaveGeneration else {
                // Nobody watches any more: the bot isn't kept off its screen,
                // and a release that fails is owed like the sheet's own.
                Self.owedReleases[self.stateKey] = viewerID
                Self.spawnOwedRelease(profile: self.profile, client: client, key: self.stateKey)
                return
            }
            self.applyLease(BotScreenLease(answer["lease"]?.objectValue))
        }
    }

    /// Hand back: the bot has control again.
    func handBack(force: Bool = false) async {
        // One that fails is owed, as the sheet's close owes it, so the sheet
        // closing while it's in flight sends no second one.
        let owes = !force && viewerID != nil
        if owes, let viewerID { Self.owedReleases[stateKey] = viewerID; Self.beginRelease(stateKey) }
        await perform { client in
            var params: [String: Any] = [:]
            if let viewerID = self.viewerID, !force { params["viewer_id"] = viewerID }
            if force { params["force"] = true }
            let answer: [String: AnyCodable]
            do {
                answer = try await client.display("display.lease.release", profile: self.profile, params: params)
            } catch let error as RpcError where error.code != Self.internalErrorCode {
                // Refused (the hold isn't this viewer's any more): not owed.
                if let viewerID = self.viewerID, Self.owedReleases[self.stateKey] == viewerID {
                    Self.owedReleases[self.stateKey] = nil
                }
                throw error
            }
            if let viewerID = self.viewerID, Self.owedReleases[self.stateKey] == viewerID {
                Self.owedReleases[self.stateKey] = nil
            }
            self.applyLease(BotScreenLease(answer["lease"]?.objectValue))
        }
        // It failed: tried again as a closed sheet's is, so closing the sheet
        // now leaves it on its way. Counted in flight until then.
        if owes, let viewerID, let client, Self.owedReleases[stateKey] == viewerID {
            Self.spawnOwedRelease(profile: profile, client: client, key: stateKey) { [weak self] answer in
                // It went through after all: the earlier failure no longer stands.
                self?.errorText = nil
                self?.applyLease(BotScreenLease(answer["lease"]?.objectValue))
            }
        }
        if owes { Self.endRelease(stateKey) }
    }

    /// The view is going: the person's hold goes with it (as closing the
    /// pane does on Hermes Desktop), then the stream.
    /// A reconnect rebuilds the sheet on the new client: the stream goes,
    /// the hold stays the user's (the same viewer id is still theirs).
    func close(reconnecting: Bool = false) {
        // Not a leave: a takeover answered meanwhile stays the user's.
        if reconnecting { detach(); return }
        leaveGeneration += 1
        // A hand back already on its way for this hold isn't sent twice; one
        // whose retries gave up, or a retry left from a hold a takeover
        // since replaced, doesn't stop this one.
        if iHold, let client, let viewerID,
           !(Self.releaseInFlight(stateKey) && Self.owedReleases[stateKey] == viewerID) {
            Self.owedReleases[stateKey] = viewerID
            Self.spawnOwedRelease(profile: profile, client: client, key: stateKey)
        }
        detach()
    }

    /// Sends the hand back owed for a bot, trying again after each of
    /// `delays`; the answer once it went through, nil if it's still owed.
    /// A later takeover of the screen cancels it, and so does Hermes
    /// refusing it (a hold that's no longer this viewer's): only a failed
    /// send or Hermes' internal error is tried again.
    @discardableResult
    static func sendOwedRelease(profile: String, client: HermesClient, key: String? = nil,
                                delays: [Duration] = releaseRetryDelays) async -> [String: AnyCodable]? {
        let key = key ?? profile
        beginRelease(key)
        defer { endRelease(key) }
        var waits = delays[...]
        while let viewerID = owedReleases[key] {
            do {
                let answer = try await client.display("display.lease.release", profile: profile,
                                                      params: ["viewer_id": viewerID])
                if owedReleases[key] == viewerID { owedReleases[key] = nil }
                return answer
            } catch let error as RpcError where error.code != internalErrorCode {
                if owedReleases[key] == viewerID { owedReleases[key] = nil }
                return nil
            } catch {
                guard let wait = waits.popFirst() else { return nil }
                try? await Task.sleep(for: wait)
            }
        }
        return nil
    }

    func type(_ text: String) {
        guard iHold else { return }
        // A pasted CRLF is one Return; sent in the page's batches, so long
        // text all goes.
        let keysyms = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map(BotScreenKey.keysym(for:))
        for start in stride(from: 0, to: keysyms.count, by: Self.keysymBatch) {
            page?.sendKeysyms(Array(keysyms[start..<min(start + Self.keysymBatch, keysyms.count)]))
        }
    }

    /// The most the page sends in one call.
    static let keysymBatch = 4096

    func press(_ key: BotScreenKey) {
        guard iHold else { return }
        page?.sendKeysyms([key.keysym])
    }

    private func perform(_ work: @escaping (HermesClient) async throws -> Void) async {
        guard let client else {
            errorText = AppLocalization.string("Not connected to Hermes.", table: .bots)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await work(client)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
            logger.notice("Bot Screen action failed: \(LogRedaction.message(error), privacy: .public)")
        }
    }

    private func apply(_ next: BotScreenStatus) {
        let wasRunning = status?.isRunning ?? false
        status = keepingNewerLease(next)
        if let pending = pendingSudo {
            pendingSudo = nil
            if pending.profileKey == next.profileKey {
                isInstalling = true
                sudoRequestID = pending.id
            }
        }
        // An ask that came before this view opened (the sheet closed and
        // reopened, or an install started elsewhere) is still answerable.
        if sudoRequestID == nil, !next.profileKey.isEmpty,
           let open = client?.pendingDisplaySudo.first(where: { $0.value == next.profileKey }) {
            isInstalling = true
            sudoRequestID = open.key
        }
        page?.setViewOnly(!iHold)
        if wasRunning, !next.isRunning { detach() }
    }

    /// A status read before another device's takeover or hand back landed
    /// keeps the newer lease (one without a lease reads as epoch 0).
    private func keepingNewerLease(_ next: BotScreenStatus) -> BotScreenStatus {
        // Across a stop or start the lease starts over: taken as it comes.
        guard let previous = status, previous.isRunning, next.isRunning,
              next.lease.epoch < previous.lease.epoch else { return next }
        let current = previous.lease
        return next.replacingLease(current)
    }

    private func applyLease(_ lease: BotScreenLease) {
        // A late answer never undoes a newer change another device made.
        guard let status, lease.epoch >= status.lease.epoch else { return }
        self.status = status.replacingLease(lease)
        page?.setViewOnly(!iHold)
    }

    // MARK: Events

    private func receive(type: String, payload: [String: AnyCodable], from sender: AnyObject?) {
        guard sender === client else { return }
        let key = payload["profile_key"]?.stringValue ?? ""
        guard let status, !key.isEmpty, key == status.profileKey else { return }
        switch type {
        case "display.lease":
            applyLease(BotScreenLease(payload["lease"]?.objectValue))
        case "display.status":
            if let next = BotScreenStatus(payload) {
                apply(next)
                if next.isRunning, stream == .idle {
                    followUpTask?.cancel()
                    followUpTask = Task { @MainActor [weak self] in
                        guard !Task.isCancelled else { return }
                        await self?.attach()
                    }
                }
            }
        case "display.install.log":
            guard let line = payload["line"]?.stringValue else { return }
            isInstalling = true
            installLog.append(line)
            if installLog.count > Self.maxLogLines { installLog.removeFirst(installLog.count - Self.maxLogLines) }
        case "display.install.done":
            installsEnded += 1
            isInstalling = false
            sudoRequestID = nil
            let code = payload["code"]?.intValue ?? 1
            if let next = payload["status"]?.objectValue.flatMap(BotScreenStatus.init) { apply(next) }
            if code == 0 {
                // Installed: the screen's own view takes over from the log.
                installLog = []
            } else {
                errorText = code == -2
                    ? AppLocalization.string("This host has no sudo. Run the install command on the host yourself.", table: .bots)
                    : AppLocalization.string("The install didn't finish. Its log is below.", table: .bots)
            }
        default:
            break
        }
    }

    private func receiveSudo(id: String, profileKey: String, from sender: AnyObject?) {
        // Any install of this bot's screen, one started elsewhere too: the
        // host waits on its password either way.
        guard sender === client, !id.isEmpty else { return }
        guard let status else {
            // Before the first status read: kept until it says whose it is.
            pendingSudo = (id, profileKey)
            return
        }
        guard profileKey == status.profileKey else { return }
        isInstalling = true
        sudoRequestID = id
    }

    // MARK: The stream

    /// Watches the screen: a ticket from `display.observe`, then the RFB
    /// stream on the app's own connection, handed to the page.
    func attach() async {
        guard !Task.isCancelled, let client, !isAway, status?.isRunning == true, page != nil else { return }
        detach(cancellingFollowUp: false)
        attachGeneration += 1
        let generation = attachGeneration
        stream = .connecting
        do {
            // The id this view minted before keeps its hold across a reconnect.
            let observed = try await client.display("display.observe", profile: profile,
                                                    params: viewerID.map { ["viewer_id": $0] } ?? [:])
            guard generation == attachGeneration else { return }
            guard let ticket = observed["ticket"]?.stringValue, let id = observed["viewer_id"]?.stringValue else {
                throw HermesError.invalidResponse
            }
            viewerID = id
            Self.viewerIDs[stateKey] = id
            viewerHash = BotScreenLease.hash(ofViewer: id)
            if let next = BotScreenStatus(observed) {
                status = keepingNewerLease(next)
                page?.setViewOnly(!iHold)
            }
            let request = try await client.displayStreamRequest(path: observed["path"]?.stringValue ?? "/api/display/ws",
                                                                ticket: ticket)
            guard generation == attachGeneration else { return }
            page?.startStream(viewOnly: !iHold, tag: generation)
            dialedAt = Date()
            let transport = URLSessionWebSocketTransport()
            self.transport = transport
            let socket = transport.makeSocket(
                request: request,
                onOpen: { [weak self] socket in
                    Task { @MainActor in self?.opened(socket, generation: generation) }
                },
                onCloseBeforeOpen: { [weak self] socket in
                    Task { @MainActor in self?.ended(socket, generation: generation) }
                }
            )
            self.socket = socket
            socket.resume()
        } catch {
            guard generation == attachGeneration else { return }
            stream = .lost(error.localizedDescription)
        }
    }

    func detach() {
        detach(cancellingFollowUp: true)
    }

    private func detach(cancellingFollowUp: Bool) {
        attachGeneration += 1
        receiveTask?.cancel()
        receiveTask = nil
        if cancellingFollowUp {
            followUpTask?.cancel()
            followUpTask = nil
        }
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        transport?.invalidate()
        transport = nil
        page?.stopStream()
        stream = .idle
    }

    /// A page ready to draw (the sheet's screen or its full screen): the
    /// newest one takes the stream, so the page it replaces stops drawing
    /// and the new one watches it from the next attach.
    func pageReady(_ ready: BotScreenPage) async {
        if let current = page, current !== ready { detach() }
        page = ready
        if status?.isRunning == true, stream == .idle { await attach() }
    }

    /// A page gone from the screen: its stream ends, unless another page
    /// has taken it since (the full screen opening or closing).
    func pageGone(_ gone: BotScreenPage) {
        guard page == nil || page === gone else { return }
        // Before the next page is ready, nothing attaches to the gone one.
        detach()
        page = nil
    }

    /// Whether a page message is about the stream now open: each attach
    /// tags the page's stream with its generation, so a stopped stream's
    /// late close or failure never ends the one that replaced it.
    func isCurrent(_ tag: Int?) -> Bool { tag == attachGeneration }
    /// The tag the page's current stream carries.
    var currentStreamTag: Int { attachGeneration }

    /// Bytes the page sends (input, when this view holds the screen).
    func pageSent(_ data: Data, tag: Int?) {
        guard isCurrent(tag) else { return }
        socket?.send(.data(data)) { _ in }
    }

    func pageConnected(tag: Int?) {
        guard isCurrent(tag), stream == .connecting else { return }
        stream = .live
        // rapidEvictions isn't reset here: an attach that's evicted at once
        // still completes its handshake first. A close after ten quiet
        // seconds starts the count over.
    }

    /// The page closed its end of the stream now open.
    func pageClosedStream(tag: Int?) {
        guard isCurrent(tag) else { return }
        socket?.cancel(with: .normalClosure, reason: nil)
    }

    /// The page's RFB handshake failed (the server refused it).
    func pageFailed(_ reason: String, tag: Int?) {
        guard isCurrent(tag), stream == .connecting || stream == .live else { return }
        detach()
        stream = .lost(reason.isEmpty ? AppLocalization.string("The screen's stream was lost.", table: .bots) : reason)
    }

    /// The app went to the background: a takeover is handed back, so the
    /// bot isn't kept off its screen while nobody watches, and the stream
    /// closes until it's watched again.
    func backgrounded() {
        isAway = true
        leaveGeneration += 1
        if iHold, let client, let viewerID,
           !(Self.releaseInFlight(stateKey) && Self.owedReleases[stateKey] == viewerID) {
            Self.owedReleases[stateKey] = viewerID
            Self.spawnOwedRelease(profile: profile, client: client, key: stateKey) { [weak self] answer in
                self?.applyLease(BotScreenLease(answer["lease"]?.objectValue))
            }
        }
        detach()
    }

    /// Back from the background: the read that follows (`load()`) watches
    /// the screen again.
    func foregrounded() {
        isAway = false
    }

    private func opened(_ socket: any HermesWebSocket, generation: Int) {
        guard generation == attachGeneration, self.socket === socket else { return }
        page?.streamOpened()
        // Off the main actor: the socket is read and its bytes encoded there,
        // and only the page's call comes here, once for what came meanwhile
        // (issue 2216).
        receiveTask = Task.detached { [weak self] in
            await BotScreenStreamPump.run(receive: { try await socket.receive() }) { [weak self] pieces in
                guard let self, generation == self.attachGeneration, self.socket === socket else { return }
                for piece in pieces { self.page?.streamData(base64: piece) }
            }
            await self?.ended(socket, generation: generation)
        }
    }

    private func ended(_ socket: any HermesWebSocket, generation: Int) {
        guard generation == attachGeneration, self.socket === socket else { return }
        let code = socket.closeCode.rawValue
        page?.streamClosed(code: code)
        socket.cancel(with: .goingAway, reason: nil)
        self.socket = nil
        transport?.invalidate()
        transport = nil
        if code == Self.controlTakenCode {
            // Someone took over from another device: watch again, on a fresh
            // ticket, a few times at most if every attach is evicted at once.
            rapidEvictions = Date().timeIntervalSince(dialedAt) < 10 ? rapidEvictions + 1 : 1
            if rapidEvictions <= Self.maxRapidEvictions {
                stream = .idle
                followUpTask?.cancel()
                followUpTask = Task { @MainActor [weak self] in
                    guard !Task.isCancelled else { return }
                    await self?.attach()
                }
                return
            }
            stream = .lost(AppLocalization.string("Someone else took control of the screen.", table: .bots))
            return
        }
        stream = code == URLSessionWebSocketTask.CloseCode.normalClosure.rawValue
            ? .idle : .lost(AppLocalization.string("The screen's stream was lost.", table: .bots))
        followUpTask?.cancel()
        followUpTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }
}

/// The page that draws a screen (BotScreenWebView), as the model drives it.
@MainActor
protocol BotScreenPage: AnyObject {
    /// Starts a stream the page tags its messages with (`tag`).
    func startStream(viewOnly: Bool, tag: Int)
    func streamOpened()
    /// The stream's next bytes, base64.
    func streamData(base64: String)
    func streamClosed(code: Int)
    func stopStream()
    func setViewOnly(_ viewOnly: Bool)
    func sendKeysyms(_ keysyms: [Int])
}

/// A screen's stream bytes on their way from the socket to the page. RFB
/// is one ordered byte stream, so what came since the last drain is handed
/// on as one piece, cut only where it's too big for one page call.
final class BotScreenStreamBuffer: @unchecked Sendable {
    /// The most bytes one page call carries (about 1.4 MB of base64).
    static let pieceBytes = 1 << 20
    /// Hard cap on buffered unread bytes (16 MiB) so a stalled WebView
    /// cannot grow RAM without bound.
    static let maxPendingBytes = 16 * 1024 * 1024

    private let lock = NSLock()
    private var pending = Data()
    private let pieceBytes: Int
    private let maxPendingBytes: Int

    init(
        pieceBytes: Int = BotScreenStreamBuffer.pieceBytes,
        maxPendingBytes: Int = BotScreenStreamBuffer.maxPendingBytes
    ) {
        self.pieceBytes = max(1, pieceBytes)
        self.maxPendingBytes = max(1, maxPendingBytes)
    }

    /// Appends `data` if it fits within `maxPendingBytes`. Returns `false`
    /// (and drops buffered bytes) on overflow so the caller can close the
    /// stream cleanly instead of growing memory unboundedly.
    @discardableResult
    func append(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard data.count <= maxPendingBytes, pending.count <= maxPendingBytes - data.count else {
            pending = Data()
            return false
        }
        pending.append(data)
        return true
    }

    /// Everything since the last drain, in order, base64 in pieces of at
    /// most `pieceBytes` bytes each; nothing when nothing came.
    func drain() -> [String] {
        lock.lock()
        let bytes = pending
        pending = Data()
        lock.unlock()
        return stride(from: 0, to: bytes.count, by: pieceBytes).map { offset in
            let start = bytes.startIndex + offset
            return bytes[start..<min(start + pieceBytes, bytes.endIndex)].base64EncodedString()
        }
    }
}

/// Reads a screen's stream and hands it to the page (issue 2216). The
/// socket is read and its bytes encoded off the main actor; `deliver`, on
/// the main actor, gets what came while it was busy in one go, in order,
/// so a busy desktop's many small updates cost the page one call per turn
/// of the main actor, not one per message.
enum BotScreenStreamPump {
    /// Returns once the socket fails (closed, or cancelled with the task),
    /// after everything read before it was delivered.
    static func run(receive: @escaping @Sendable () async throws -> URLSessionWebSocketTask.Message,
                    buffer: BotScreenStreamBuffer = BotScreenStreamBuffer(),
                    deliver: @escaping @MainActor @Sendable ([String]) -> Void) async {
        // One wake waits at most: those that came while a delivery ran are
        // all in the buffer for the next one.
        let (wakes, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signal.finish() }
                while !Task.isCancelled {
                    guard let message = try? await receive() else { return }
                    switch message {
                    case .data(let data):
                        guard buffer.append(data) else { return }
                    case .string(let text):
                        guard buffer.append(Data(text.utf8)) else { return }
                    @unknown default: continue
                    }
                    signal.yield()
                }
            }
            group.addTask {
                for await _ in wakes {
                    let pieces = buffer.drain()
                    if !pieces.isEmpty { await deliver(pieces) }
                }
                let rest = buffer.drain()
                if !rest.isEmpty, !Task.isCancelled { await deliver(rest) }
            }
        }
    }
}

/// Which bots' hosts can have a screen, as last read: a bot's Screen entries
/// show only once its host said it can (Eric 2026-11-05).
@MainActor
final class BotScreenSupport: ObservableObject {
    @Published private(set) var supported: [String: Bool] = [:]
    private var reading: Set<String> = []
    private var generation = 0
    private weak var readFrom: HermesClient?
    // nonisolated(unsafe): deinit cancels them; cancel() is thread-safe.
    nonisolated(unsafe) private var probeTasks: [String: Task<Void, Never>] = [:]
    nonisolated(unsafe) private var retryTasks: [String: Task<Void, Never>] = [:]

    deinit {
        probeTasks.values.forEach { $0.cancel() }
        retryTasks.values.forEach { $0.cancel() }
    }

    func isSupported(_ profile: String) -> Bool { supported[profile] == true }

    /// Reads it once per profile and connection; a read that failed is
    /// tried again a few times.
    func check(_ profile: String, client: HermesClient?, attempt: Int = 0) {
        guard let client else { return }
        // Another server (a new client): what was read stood for the old one.
        if readFrom !== client {
            reset()
            readFrom = client
        }
        guard supported[profile] == nil, !reading.contains(profile) else { return }
        reading.insert(profile)
        retryTasks.removeValue(forKey: profile)?.cancel()
        let generation = self.generation
        probeTasks[profile]?.cancel()
        probeTasks[profile] = Task { @MainActor [weak self, weak client] in
            defer {
                if let self, generation == self.generation {
                    self.reading.remove(profile)
                    self.probeTasks.removeValue(forKey: profile)
                }
            }
            guard let client else { return }
            do {
                let answer = try await client.display("display.status", profile: profile)
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                // An answer it can't read is not a no: read again next time.
                if let status = BotScreenStatus(answer) { self.supported[profile] = status.isSupported }
            } catch let error as RpcError where error.code == HermesClient.methodNotFoundCode {
                guard let self, !Task.isCancelled, generation == self.generation else { return }
                self.supported[profile] = false
            } catch is CancellationError {
                return
            } catch {
                // Not known: read again shortly, while still on this server.
                guard let self, !Task.isCancelled, generation == self.generation, attempt < 3 else { return }
                self.retryTasks[profile]?.cancel()
                self.retryTasks[profile] = Task { @MainActor [weak self, weak client] in
                    do {
                        try await Task.sleep(for: .seconds(15))
                    } catch {
                        return
                    }
                    guard let self, !Task.isCancelled, let client, generation == self.generation else { return }
                    self.retryTasks.removeValue(forKey: profile)
                    self.check(profile, client: client, attempt: attempt + 1)
                }
            }
        }
    }

    func reset() {
        // A probe still under way answers for the old server: dropped.
        generation += 1
        reading = []
        supported = [:]
        probeTasks.values.forEach { $0.cancel() }
        probeTasks.removeAll()
        retryTasks.values.forEach { $0.cancel() }
        retryTasks.removeAll()
    }
}
