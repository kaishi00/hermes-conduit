//
//  BotPets.swift
//  Conduit
//
//  Hermes' pets (petdex): each bot's pet, read from its own profile through
//  Hermes' `pet.*` gateway calls (`display.pet` in its config.yaml), the
//  same ones Conduit for desktop and Hermes Desktop use. The phone shows a
//  small one (Eric, 2026-12-14: "it can't be a big sprite walking around a
//  small screen"): in a chat's working line and on Bots Home's faces, and
//  picks them in Settings > Appearance and Edit Bot. No pet floats over the
//  phone's screen.
//

import SwiftUI
import UIKit

/// A pet's pose, as Hermes names its sheet's rows.
enum PetPose: String, CaseIterable, Sendable {
    case idle, run, review, wave, jump, failed, waiting

    /// The pose for what a bot is doing, highest first as Hermes orders it:
    /// failed, waiting on you, thinking, at work, idle.
    static func of(needsYou: Bool, running: Bool, thinking: Bool = false, failed: Bool = false) -> PetPose {
        if failed { return .failed }
        if needsYou { return .waiting }
        if running { return thinking ? .review : .run }
        return .idle
    }

    /// The row names a sheet may give this pose.
    fileprivate var rowNames: [String] {
        switch self {
        case .idle: ["idle"]
        case .run: ["run", "running"]
        case .review: ["review"]
        case .wave: ["wave", "waving"]
        case .jump: ["jump", "jumping"]
        case .failed: ["failed"]
        case .waiting: ["waiting"]
        }
    }
}

/// A bot's pet, its sheet decoded once: a new read of the same revision
/// keeps the one already held.
final class PetSheet: @unchecked Sendable {
    /// The rows of a petdex/Codex sheet, top to bottom, when Hermes doesn't name them.
    static let defaultRows = ["idle", "running-right", "running-left", "waving", "jumping", "failed", "waiting", "running", "review"]

    let slug: String
    let displayName: String
    let revision: String
    let image: CGImage
    let frameWidth: CGFloat
    let frameHeight: CGFloat
    let rows: [String]
    let framesPerState: Int
    let framesByState: [String: Int]
    let loopSeconds: Double
    private var cells: [Int: CGImage] = [:]

    init(slug: String, displayName: String, revision: String, image: CGImage,
         frameWidth: CGFloat, frameHeight: CGFloat, rows: [String],
         framesPerState: Int, framesByState: [String: Int], loopSeconds: Double) {
        self.slug = slug
        self.displayName = displayName
        self.revision = revision
        self.image = image
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.rows = rows.isEmpty ? Self.defaultRows : rows
        self.framesPerState = max(1, framesPerState)
        self.framesByState = framesByState
        self.loopSeconds = max(0.2, loopSeconds)
    }

    /// The sheet row and its frame count for a pose. A pose the sheet has
    /// no frames for (an older 8-row sheet has no `waiting`) plays idle, as
    /// Hermes does.
    func row(for pose: PetPose) -> (row: Int, frames: Int) {
        func index(_ pose: PetPose) -> Int? {
            pose.rowNames.lazy.compactMap { self.rows.firstIndex(of: $0) }.first
        }
        func count(_ pose: PetPose) -> Int { framesByState[pose.rawValue] ?? framesPerState }
        if let row = index(pose), count(pose) > 0 { return (row, count(pose)) }
        return (index(.idle) ?? 0, max(1, count(.idle)))
    }

    /// One cell of the sheet, cut once (on the main thread, where it's drawn).
    func cell(row: Int, column: Int) -> CGImage? {
        let key = row * 1000 + column
        if let cut = cells[key] { return cut }
        let rect = CGRect(x: CGFloat(column) * frameWidth, y: CGFloat(row) * frameHeight,
                          width: frameWidth, height: frameHeight)
        guard let cut = image.cropping(to: rect) else { return nil }
        cells[key] = cut
        return cut
    }

    /// A sheet from `pet.info`'s answer; nil while the bot has no pet or
    /// its picture doesn't decode.
    static func from(_ answer: [String: AnyCodable]) -> PetSheet? {
        guard answer["enabled"]?.boolValue == true,
              let base64 = answer["spritesheetBase64"]?.stringValue,
              let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let image = UIImage(data: data)?.cgImage else { return nil }
        return from(answer, image: image)
    }

    /// A sheet from `pet.info`'s answer over a picture already held (an
    /// unchanged sheet comes back without its bytes).
    static func from(_ answer: [String: AnyCodable], image: CGImage) -> PetSheet {
        var byState: [String: Int] = [:]
        for (name, value) in answer["framesByState"]?.objectValue ?? [:] {
            if let count = value.intValue { byState[name] = count }
        }
        let slug = answer["slug"]?.stringValue ?? ""
        return PetSheet(
            slug: slug,
            displayName: answer["displayName"]?.stringValue ?? slug,
            revision: answer["spritesheetRevision"]?.stringValue ?? "",
            image: image,
            frameWidth: CGFloat(answer["frameW"]?.doubleValue ?? 192),
            frameHeight: CGFloat(answer["frameH"]?.doubleValue ?? 208),
            rows: answer["stateRows"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            framesPerState: answer["framesPerState"]?.intValue ?? 6,
            framesByState: byState,
            loopSeconds: (answer["loopMs"]?.doubleValue ?? 1100) / 1000
        )
    }
}

/// One pet in Hermes' gallery.
struct PetGalleryEntry: Identifiable, Equatable, Sendable {
    let slug: String
    let displayName: String
    let installed: Bool
    let spritesheetURL: String?
    let curated: Bool
    var id: String { slug }
}

/// Hermes' gallery for a bot: every pet, which it has installed and picked.
struct PetGallery: Equatable, Sendable {
    var enabled: Bool
    var active: String
    var pets: [PetGalleryEntry]

    init(enabled: Bool, active: String, pets: [PetGalleryEntry]) {
        self.enabled = enabled
        self.active = active
        self.pets = pets
    }

    init(_ answer: [String: AnyCodable]) {
        enabled = answer["enabled"]?.boolValue ?? false
        active = answer["active"]?.stringValue ?? ""
        pets = (answer["pets"]?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue, let slug = object["slug"]?.stringValue, !slug.isEmpty else { return nil }
            return PetGalleryEntry(
                slug: slug,
                displayName: object["displayName"]?.stringValue ?? slug,
                installed: object["installed"]?.boolValue ?? false,
                spritesheetURL: object["spritesheetUrl"]?.stringValue,
                curated: object["curated"]?.boolValue ?? false
            )
        }
    }

    /// The gallery for a search: the bot's own pet, then installed ones and
    /// Hermes' curated picks, then by name; at most `cap` until a search
    /// narrows it.
    func ranked(_ query: String, cap: Int = 60) -> [PetGalleryEntry] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = words.isEmpty ? pets : pets.filter {
            $0.displayName.localizedCaseInsensitiveContains(words) || $0.slug.localizedCaseInsensitiveContains(words)
        }
        func rank(_ pet: PetGalleryEntry) -> Int {
            if pet.slug == active { return 0 }
            if pet.installed { return 1 }
            return pet.curated ? 2 : 3
        }
        let sorted = matches.sorted {
            let (a, b) = (rank($0), rank($1))
            if a != b { return a < b }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        return Array(sorted.prefix(words.isEmpty ? cap : sorted.count))
    }
}

extension HermesClient {
    /// One of Hermes' `pet.*` methods, for a bot's profile (every handler
    /// answers for the profile it's given).
    func pet(_ method: String, profile: String, params: [String: Any] = [:]) async throws -> [String: AnyCodable] {
        try await display(method, profile: profile, params: params)
    }
}

/// A line a bot said through its pet with the plugin's `conduit_pet_say`
/// (GET /pet-said): the phone shows it in the working line, beside the pet.
struct PetSaidLine: Equatable, Sendable {
    static let capability = "pet-said"
    static let path = "/api/plugins/conduit_push/pet-said"

    enum Tone: String, Sendable { case info, wait, error, success }

    let id: String
    let text: String
    let tone: Tone?
    /// When it stops showing, on this phone's clock.
    let until: Date

    /// The route's answer as a line, timed from `seen` (when it was first
    /// read here) for as long as the bot asked, two minutes at most; nil
    /// when there's none.
    init?(_ answer: [String: Any], seen: Date) {
        guard let said = answer["said"] as? [String: Any],
              let id = said["id"] as? String, !id.isEmpty,
              let raw = said["text"] as? String,
              case let text = raw.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let at = (said["at"] as? NSNumber)?.doubleValue,
              let until = (said["until"] as? NSNumber)?.doubleValue,
              at.isFinite, until.isFinite, until > at else { return nil }
        self.id = id
        self.text = String(text.prefix(140))
        self.tone = (said["tone"] as? String).flatMap(Tone.init(rawValue:))
        self.until = seen.addingTimeInterval(min(120, until - at))
    }
}

/// One read of GET /pet-said.
enum PetSaidRead {
    /// Nothing to ask: not connected, or the plugin has no /pet-said.
    case none
    /// The read failed: what showed stays.
    case failed
    case read([String: Any])
}

/// Every bot's pet the phone has read, by dashboard and profile.
@MainActor
final class BotPets: ObservableObject {
    static let shared = BotPets()

    /// A read's recheck: a pet picked elsewhere (Hermes Desktop, Conduit for
    /// desktop, `/pet` in the TUI) shows within this long.
    static let recheckSeconds: TimeInterval = 120
    /// How soon a read waiting for a client looks again.
    static let noClientSeconds: TimeInterval = 3
    /// How soon a read that failed is tried again (the picker says so).
    static let failedSeconds: TimeInterval = 15
    /// Whether this phone shows pets at all.
    static let shownKey = "conduit.pets.show"
    /// Whether a bot's pet stands in for its picture (BotPetPicture), off
    /// until picked: a bot's own photo is its look first.
    static let picturesKey = "conduit.pets.pictures"

    /// A key that isn't here hasn't been read; nil, read and no pet.
    @Published private(set) var sheets: [String: PetSheet?] = [:]
    private var readAt: [String: Date] = [:]
    private var reading: [String: Task<Bool, Never>] = [:]
    /// Bumped by a fresh read: an older read's answer, still on its way,
    /// then writes nothing.
    private var generation: [String: Int] = [:]
    /// Keys whose last read failed and that haven't been read since.
    @Published private(set) var failed: Set<String> = []
    /// Dashboards whose Hermes has no `pet.*` (older than pets).
    private var unsupported: Set<String> = []

    /// The client and dashboard the phone is on now.
    var current: () -> (client: HermesClient?, dashboard: String) = {
        let state = AppStateRuntimeRegistry.shared.existing
        return (state?.client, state?.activeDashboardID?.uuidString ?? "")
    }

    static func key(dashboard: String, profile: String) -> String {
        let name = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(dashboard)\n\((name.isEmpty ? "default" : name).lowercased())"
    }

    /// The bot's pet on the dashboard on screen, if it has one and it's been read.
    func pet(for profile: String) -> PetSheet? {
        guard let held = sheets[Self.key(dashboard: current().dashboard, profile: profile)] else { return nil }
        return held
    }

    /// Whether the bot's pet has been read (the picker waits before saying "None").
    func isRead(_ profile: String) -> Bool {
        sheets[Self.key(dashboard: current().dashboard, profile: profile)] != nil
    }

    /// Whether the bot's pet was read, or its read failed: either way the
    /// picker stops waiting (its gallery reads on its own).
    func isSettled(_ profile: String) -> Bool {
        let key = Self.key(dashboard: current().dashboard, profile: profile)
        return sheets[key] != nil || failed.contains(key)
    }

    /// Keeps the bot's pet read while the view that calls it shows: now,
    /// then on each recheck, until the view's task is cancelled.
    func follow(_ profile: String) async {
        while !Task.isCancelled {
            await want(profile)
            // No client yet (still connecting): look again soon; a read
            // that failed again in a little while; else at the recheck.
            let now = current()
            let wait = now.client == nil ? Self.noClientSeconds
                : failed.contains(Self.key(dashboard: now.dashboard, profile: profile)) ? Self.failedSeconds
                : Self.recheckSeconds
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    /// Reads the bot's pet unless a read is going or one is recent.
    func want(_ profile: String) async {
        let now = current()
        let key = Self.key(dashboard: now.dashboard, profile: profile)
        if let at = readAt[key], Date().timeIntervalSince(at) < Self.recheckSeconds { return }
        await read(profile)
    }

    /// Reads a bot's pet: the cheap `pet.info.meta` first, then the sheet
    /// only when its revision isn't the one held. A read already going is
    /// joined; `fresh` (after a pick) reads again at once, and an older read
    /// still going writes nothing, so an answer from before the pick never stands.
    func read(_ profile: String, fresh: Bool = false) async {
        let now = current()
        guard let client = now.client else { return }
        noteClient(client, dashboard: now.dashboard)
        guard !unsupported.contains(now.dashboard) else { return }
        let key = Self.key(dashboard: now.dashboard, profile: profile)
        // After a pick, a read that may have started before it doesn't count:
        // this one asks Hermes again whatever else is going.
        if !fresh, let going = reading[key] {
            await going.value
            return
        }
        if fresh { generation[key, default: 0] += 1 }
        let gen = generation[key, default: 0]
        let task = Task { await self.readNow(profile, key: key, client: client, dashboard: now.dashboard, gen: gen) }
        reading[key] = task
        let read = await task.value
        if reading[key] == task { reading[key] = nil }
        // A pick saved but not read back yet: once more shortly, so the old
        // pet doesn't stay up for the 2-minute recheck.
        if fresh, !read {
            try? await Task.sleep(for: .seconds(2))
            _ = await readNow(profile, key: key, client: client, dashboard: now.dashboard, gen: gen)
        }
    }

    /// Whether Hermes answered. A read a fresher one overtook writes nothing.
    @discardableResult
    private func readNow(_ profile: String, key: String, client: HermesClient, dashboard: String, gen: Int) async -> Bool {
        readAt[key] = Date()
        func keep(_ sheet: PetSheet?) {
            guard generation[key, default: 0] == gen else { return }
            sheets[key] = .some(sheet)
            if failed.contains(key) { failed.remove(key) }
        }
        do {
            let meta = try await client.pet("pet.info.meta", profile: profile)
            guard meta["enabled"]?.boolValue == true else {
                keep(nil)
                return true
            }
            let held = sheets[key] ?? nil
            let slug = meta["slug"]?.stringValue ?? ""
            // The same sheet: nothing to fetch.
            if let held, held.slug == slug, held.revision == meta["spritesheetRevision"]?.stringValue {
                if generation[key, default: 0] == gen, failed.contains(key) { failed.remove(key) }
                return true
            }
            var params: [String: Any] = [:]
            if let held, held.slug == slug { params["knownRevision"] = held.revision }
            let info = try await client.pet("pet.info", profile: profile, params: params)
            if info["enabled"]?.boolValue != true {
                keep(nil)
            } else if info["spritesheetUnchanged"]?.boolValue == true, let held {
                keep(PetSheet.from(info, image: held.image))
            } else {
                keep(PetSheet.from(info))
            }
            return true
        } catch let error as RpcError where error.code == HermesClient.methodNotFoundCode {
            unsupported.insert(dashboard)
            keep(nil)
            return true
        } catch {
            // Kept as it was; the next want reads again. An overtaken read
            // leaves the newer one's time alone.
            if generation[key, default: 0] == gen { readAt[key] = nil }
            if generation[key, default: 0] == gen, !failed.contains(key) { failed.insert(key) }
            return false
        }
    }

    /// The client each dashboard was last read on: a new one (a reconnect,
    /// perhaps to an updated Hermes) asks again whether it has pets.
    /// Held weakly and compared by identity: a released client's address
    /// can be reused by the next one, so an identifier alone could match.
    private final class WeakClient { weak var client: HermesClient?; init(_ c: HermesClient) { client = c } }
    private var clients: [String: WeakClient] = [:]

    private func noteClient(_ client: HermesClient, dashboard: String) {
        guard clients[dashboard]?.client !== client else { return }
        clients[dashboard] = WeakClient(client)
        unsupported.remove(dashboard)
    }

    /// Whether the dashboard on screen's Hermes has pets at all.
    var served: Bool { !unsupported.contains(current().dashboard) }

    // MARK: What the bot says through its pet

    /// How often the working line asks what its bot is saying (GET /pet-said).
    static let saidSeconds: TimeInterval = 5

    /// The lines each bot is saying through its pet now, by key; a line
    /// past its time is left out by `said(for:)`.
    @Published private(set) var said: [String: PetSaidLine] = [:]
    /// The pace of `followSaid` (tests make it quick).
    var saidPace: TimeInterval = saidSeconds
    /// When each line was first read here: it lasts as long as the bot
    /// asked from then, whatever the host's clock says.
    private var saidSeen: [String: Date] = [:]

    /// Reads the line for the dashboard on screen: nil when there's none,
    /// or its plugin has no /pet-said; a failed read keeps what showed.
    var readSaid: @MainActor (_ profile: String) async -> PetSaidRead = { profile in
        guard let state = AppStateRuntimeRegistry.shared.existing, state.isConnected,
              state.notifierPlugin.reports(PetSaidLine.capability), let bridge = state.dashboardTicketBridge else { return .none }
        let path = DashboardPath.withProfile(PetSaidLine.path, profile: profile)
        guard let answer = try? await bridge.requestJSON(path: path, timeoutMilliseconds: 6_000) else { return .failed }
        return .read(answer)
    }

    /// What the bot is saying through its pet now, on the dashboard on screen.
    func said(for profile: String, now: Date = Date()) -> PetSaidLine? {
        guard let line = said[Self.key(dashboard: current().dashboard, profile: profile)], line.until > now else { return nil }
        return line
    }

    /// Keeps the bot's line read while the working line shows: every
    /// `saidSeconds`, sooner as a line runs out, until the task is cancelled.
    func followSaid(_ profile: String) async {
        while !Task.isCancelled {
            let key = Self.key(dashboard: current().dashboard, profile: profile)
            switch await readSaid(profile) {
            case .none:
                if said[key] != nil { said[key] = nil }
            case .failed:
                break
            case .read(let answer):
                let now = Date()
                let id = (answer["said"] as? [String: Any])?["id"] as? String
                if let id, saidSeen[id] == nil { saidSeen[id] = now }
                if saidSeen.count > 64 { saidSeen = saidSeen.filter { now.timeIntervalSince($0.value) < 300 } }
                // A line past its time here goes, even while a host's clock behind ours still has it.
                let line = PetSaidLine(answer, seen: id.flatMap { saidSeen[$0] } ?? now).flatMap { $0.until > now ? $0 : nil }
                if said[key] != line { said[key] = line }
            }
            let ends = said[key].map { $0.until.timeIntervalSinceNow } ?? saidPace
            try? await Task.sleep(for: .seconds(max(min(0.25, saidPace), min(saidPace, ends))))
        }
    }

    // MARK: The picker's calls

    func gallery(_ profile: String) async throws -> PetGallery {
        guard let client = current().client else { throw HermesError.notConnected }
        return PetGallery(try await client.pet("pet.gallery", profile: profile))
    }

    /// A pet's first idle frame, for the picker: Hermes reads the gallery's
    /// file, which the phone can't always reach.
    func thumb(_ profile: String, pet: PetGalleryEntry) async -> UIImage? {
        guard let client = current().client,
              let answer = try? await client.pet("pet.thumb", profile: profile,
                                                 params: ["slug": pet.slug, "url": pet.spritesheetURL ?? ""]),
              answer["ok"]?.boolValue == true,
              let uri = answer["dataUri"]?.stringValue,
              let comma = uri.firstIndex(of: ","),
              let data = Data(base64Encoded: String(uri[uri.index(after: comma)...])) else { return nil }
        return UIImage(data: data)
    }

    /// Gives the bot this pet: Hermes installs it if it has to and makes it
    /// the bot's own (`display.pet`).
    func choose(_ slug: String, for profile: String) async throws {
        guard let client = current().client else { throw HermesError.notConnected }
        _ = try await client.pet("pet.select", profile: profile, params: ["slug": slug])
        await read(profile, fresh: true)
    }

    /// Puts the bot's pet away (`display.pet.enabled` off); it stays
    /// installed to pick again.
    func turnOff(for profile: String) async throws {
        guard let client = current().client else { throw HermesError.notConnected }
        _ = try await client.pet("pet.disable", profile: profile)
        await read(profile, fresh: true)
    }
}
