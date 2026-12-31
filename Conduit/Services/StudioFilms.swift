import AVFoundation
import Foundation

// Conduit Studio on the phone (stage 2 of Studio on iPhone). A film lives
// where its footage is made, on the person's computer or their own Hermes
// host, never on a service outside their machines (Eric, 2026-12-14).
// Conduit for desktop keeps a copy of each film on the host (the notifier's
// `/studio/films` routes, capability `studio-films`): the film's record as
// Studio shows it, small previews and an inbox. The phone reads the copy,
// plays the previews and writes what the person does into the inbox; the
// computer does each entry once, the next time Studio is open there, and
// the host says how it went.

/// A film in the list (`GET /studio/films`).
struct StudioFilmSummary: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    /// The computer the film lives on, by the name Studio gave it; "" when unknown.
    let computerName: String
    /// Whether that computer's Studio is open now, so what the phone sends is done at once.
    let online: Bool
    /// The film lives on the Hermes host itself (Studio's engine there, the computer `hermes-host`), where its cuts are made.
    let onHost: Bool
    let updated: Date?
    /// What the phone sent that the computer hasn't done yet.
    let waiting: Int

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, StudioFilmsClient.isFilmID(id) else { return nil }
        self.id = id
        title = StudioFilmsClient.text(raw["title"]) ?? id
        computerName = StudioFilmsClient.text(raw["computer_name"]) ?? ""
        online = raw["online"] as? Bool ?? false
        onHost = StudioFilmsClient.text(raw["computer"]) == StudioFilmsClient.hostComputer
        updated = PagesClient.date(raw["updated"])
        waiting = (raw["waiting"] as? NSNumber)?.intValue ?? 0
    }
}

/// One of the film's two Cuts, as its preview plays it.
struct StudioCut: Equatable {
    /// Studio's key for this version of the Cut: a note names the version it was written on.
    let key: String?
    /// The Cut's file in the film, which its preview is kept under.
    let file: String
    let frames: Int
    let fps: Double
    /// Its number among the film's Cuts, which the agents are told too; nil
    /// from a Studio that doesn't number them yet.
    let version: Int?
    /// When it was made.
    let made: Date?

    init?(_ raw: Any?) {
        guard let raw = raw as? [String: Any], let file = StudioFilmsClient.text(raw["file"]) else { return nil }
        self.file = file
        key = StudioFilmsClient.text(raw["key"])
        frames = (raw["frames"] as? NSNumber)?.intValue ?? 0
        self.fps = StudioCut.rate((raw["fps"] as? NSNumber)?.doubleValue) ?? 30
        version = StudioCut.number(raw["version"])
        made = StudioCut.time(raw["at"])
    }

    /// A Cut's number as Studio counts them, from 1.
    static func number(_ raw: Any?) -> Int? {
        guard let number = (raw as? NSNumber)?.intValue, number > 0 else { return nil }
        return number
    }

    /// Studio keeps a Cut's time in milliseconds, where the host's own times are in seconds.
    static func time(_ raw: Any?) -> Date? {
        guard let time = (raw as? NSNumber)?.doubleValue, time.isFinite, time > 0 else { return nil }
        return Date(timeIntervalSince1970: time > 1e11 ? time / 1000 : time)
    }

    /// A frame rate a film can have (1 to 1000 a second), else nil.
    static func rate(_ fps: Double?) -> Double? {
        guard let fps, fps.isFinite, fps >= 1, fps <= 1000 else { return nil }
        return fps
    }

    var seconds: Double { Double(frames) / fps }

    /// The frame shown at `seconds` into the Cut.
    func frame(at seconds: Double) -> Int {
        guard seconds.isFinite else { return 0 }
        // clamped before it's a whole number, so no time converts out of range
        let frame = (max(0, seconds) * fps).rounded(.down)
        let last = frames > 0 ? frames - 1 : Int(Int32.max)
        // converted only when it fits, then compared as whole numbers, so no rounding of `last` moves it
        guard let index = Int(exactly: frame) else { return last }
        return min(index, last)
    }
}

/// A change the person wrote in Studio (Your changes).
struct StudioChange: Identifiable, Equatable {
    let id: String
    let text: String
    /// `draft` (written, not sent yet), `kept`, `parked` or `sent`.
    let status: String
    /// Where it was written: "Working Cut", a shot, the Shelf.
    let seenIn: String?
    /// Seconds into the Cut it points at, when it points at one.
    let at: Double?
    /// The number of the Cut it was written on; nil when it wasn't on one, or Studio didn't say.
    let cutVersion: Int?
    let created: Date?

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, let text = StudioFilmsClient.text(raw["text"]) else { return nil }
        self.id = id
        self.text = text
        status = raw["status"] as? String ?? "draft"
        seenIn = StudioFilmsClient.text(raw["seenIn"])
            ?? ((raw["asset"] as? [String: Any]).flatMap { StudioFilmsClient.text($0["title"]) })
        if let frames = raw["cutFrames"] as? [NSNumber], let first = frames.first {
            let frame = first.doubleValue
            if let fps = StudioCut.rate((raw["fps"] as? NSNumber)?.doubleValue), frame.isFinite, frame >= 0 {
                at = frame / fps
            } else {
                at = nil
            }
        } else {
            at = nil
        }
        cutVersion = StudioCut.number(raw["cutVersion"])
        created = PagesClient.date(raw["created"])
    }

    var isDraft: Bool { status == "draft" }
}

/// A file on the film's Shelf.
struct StudioShelfItem: Identifiable, Equatable {
    let id: String
    let title: String
    /// `image`, `video` or `audio`, else what Studio named (`media(_:file:)`).
    let kind: String
    let note: String
    /// Who made it: an agent's name, or the person's own.
    let by: String
    let version: Int
    let approved: Bool
    let declined: Bool
    let mine: Bool
    /// The file in the film, which its preview is kept under.
    let file: String
    let created: Date?

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, let file = StudioFilmsClient.text(raw["file"]) else { return nil }
        self.id = id
        self.file = file
        title = StudioFilmsClient.text(raw["title"]) ?? (file as NSString).lastPathComponent
        kind = Self.media(raw["kind"] as? String ?? "", file: file)
        note = StudioFilmsClient.text(raw["note"]) ?? ""
        by = StudioFilmsClient.text(raw["by"]) ?? ""
        version = (raw["version"] as? NSNumber)?.intValue ?? 1
        approved = raw["approved"] as? Bool ?? false
        declined = raw["declined"] as? Bool ?? false
        mine = raw["mine"] as? Bool ?? false
        created = PagesClient.date(raw["created"])
    }

    /// Waiting for the person's answer.
    var isOpen: Bool { !approved && !declined }

    /// What a Shelf file is to the phone. Studio names a file's kind by its
    /// format (`mp4`, `png`, `wav`: production.ts's publish), so it's read
    /// from the file's name, as Studio does when it makes the previews
    /// (mirror.ts's SHELF_KIND); one already named as media stays, and any
    /// other keeps Studio's word for it.
    static func media(_ kind: String, file: String) -> String {
        if ["image", "video", "audio"].contains(kind) { return kind }
        switch (file as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "webm", "m4v", "mkv", "avi": return "video"
        case "png", "jpg", "jpeg", "webp", "gif", "heic", "avif": return "image"
        case "mp3", "wav", "m4a", "aac", "ogg", "flac": return "audio"
        default: return kind
        }
    }
}

/// Something the phone sent, as the film's inbox keeps it.
struct StudioInboxEntry: Identifiable, Equatable {
    enum State: String {
        case waiting, applied, refused
    }

    let id: String
    let op: String
    /// The words sent, when it carried any.
    let text: String?
    let state: State
    /// Why the computer refused it.
    let why: String?
    let at: Date?

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, let act = raw["act"] as? [String: Any],
              let op = act["op"] as? String else { return nil }
        self.id = id
        self.op = op
        text = StudioFilmsClient.text(act["text"]) ?? StudioFilmsClient.text(act["why"])
        state = State(rawValue: raw["state"] as? String ?? "") ?? .waiting
        why = StudioFilmsClient.text(raw["why"])
        at = PagesClient.date(raw["at"])
    }
}

/// A file an agent asked the person to make elsewhere (Studio's For you):
/// the agent leaves a prompt to copy, and the file the person gives fills it.
struct StudioNeed: Identifiable, Equatable {
    let id: String
    /// What to make, as the agent would prompt a generator.
    let prompt: String
    /// `image`, `video` or `audio`.
    let kind: String
    /// The picture's shape, e.g. 16:9 or 1920×1080; "" when the agent named none.
    let shape: String
    let seconds: Double?
    let note: String
    /// The agent that asked, by its id in the film.
    let by: String
    /// The generator the prompt is written for, e.g. Midjourney; "" when none.
    let tool: String
    let created: Date?
    /// Given a file, or said not needed: no longer asked.
    let open: Bool

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, let prompt = StudioFilmsClient.text(raw["prompt"]) else { return nil }
        self.id = id
        self.prompt = prompt
        kind = raw["kind"] as? String ?? "image"
        shape = StudioFilmsClient.text(raw["shape"]) ?? ""
        let seconds = (raw["seconds"] as? NSNumber)?.doubleValue
        self.seconds = seconds.flatMap { $0.isFinite && $0 > 0 && $0 < 1e6 ? $0 : nil }
        note = StudioFilmsClient.text(raw["note"]) ?? ""
        by = StudioFilmsClient.text(raw["by"]) ?? ""
        tool = StudioFilmsClient.text(raw["tool"]) ?? ""
        created = PagesClient.date(raw["created"])
        open = StudioFilmsClient.text(raw["filled"]) == nil && !(raw["dropped"] as? Bool ?? false)
    }

    /// Whether the photo library can fill it: a still or a clip (a sound comes from Files).
    var pickable: Bool { kind == "image" || kind == "video" }

    /// Whether the phone can fill it at all: Photos for a still or a clip, Files for a sound.
    var fillable: Bool { pickable || kind == "audio" }
}

/// One of the Plan's pages (Start here first), as Studio keeps it.
struct StudioPage: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let text: String
    let edited: Date?
    /// Who wrote the newest version: an agent's name, `you`, or "edited in the folder".
    let by: String
    /// The page names a folder of the computer, hidden in this copy: it's
    /// changed in Studio there, since a save from here would write the hidden text.
    let local: Bool

    init?(_ raw: [String: Any]) {
        guard let name = StudioFilmsClient.text(raw["name"]) else { return nil }
        self.name = name
        text = raw["text"] as? String ?? ""
        edited = PagesClient.date(raw["edited"])
        by = StudioFilmsClient.text(raw["by"]) ?? ""
        local = raw["local"] as? Bool == true
    }
}

/// An agent working on the film, and how the Room talks with it.
struct StudioAgent: Identifiable, Equatable {
    enum Talk: Equatable {
        /// A Hermes bot's chat for the film, in Conduit's chats: its session
        /// and the bot's profile, which the Room opens it on.
        case docked(chatName: String, session: String, profile: String?)
        /// A conversation Studio runs itself (Codex, or a Claude Code Studio started), shown whole in the Room.
        case stream
        /// It reaches Studio over its tools only.
        case toolsOnly
    }

    let id: String
    let name: String
    /// `working`, `idle`, `waiting` or `gone`.
    let state: String
    /// What it says it's doing, "" when nothing.
    let status: String
    /// Studio can wake it: what's sent to it is read now, not once it looks.
    let live: Bool
    let talk: Talk

    init?(_ raw: [String: Any], film: String) {
        guard let id = raw["id"] as? String, let name = StudioFilmsClient.text(raw["name"]) else { return nil }
        self.id = id
        self.name = name
        state = raw["state"] as? String ?? "idle"
        status = StudioFilmsClient.text(raw["status"]) ?? ""
        live = raw["live"] as? Bool ?? false
        talk = Self.talk(raw, film: film)
    }

    /// Studio's roomTalk: a Hermes bot with a chat is docked; Codex, or a
    /// Claude Code whose session Studio started, is a stream.
    static func talk(_ raw: [String: Any], film: String) -> Talk {
        switch raw["kind"] as? String {
        case "hermes":
            guard let session = StudioFilmsClient.text(raw["chat"]) else { return .toolsOnly }
            return .docked(chatName: StudioFilmsClient.text(raw["chatName"]) ?? "\(film.prefix(80)) · Studio",
                           session: session, profile: StudioFilmsClient.text(raw["profile"]))
        case "codex":
            return .stream
        case "claude-code":
            return (raw["sessionId"] as? String)?.hasPrefix("studio-claude-") == true ? .stream : .toolsOnly
        default:
            return .toolsOnly
        }
    }
}

/// A line of the Room's conversation with an agent Studio runs.
struct StudioChatLine: Equatable {
    /// `you`, `agent` or `studio` (Studio's own word on what happened).
    let by: String
    let text: String
    let at: Date?

    init?(_ raw: [String: Any]) {
        guard let text = raw["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        by = raw["by"] as? String ?? "agent"
        self.text = text
        at = PagesClient.date(raw["t"])
    }
}

/// A film's copy (`GET /studio/films/{film}`): what the phone's Studio shows.
/// Equatable so a read that brings back the same film changes nothing on screen.
struct StudioFilm: Equatable {
    let id: String
    let title: String
    let computerName: String
    let online: Bool
    /// The film lives on the Hermes host itself, where its cuts are made.
    let onHost: Bool
    /// The record's time as the host keeps it, sent back with each act as
    /// `seen`, so the computer can tell one made on an older picture.
    let updatedStamp: Double?
    let working: StudioCut?
    let approved: StudioCut?
    let changes: [StudioChange]
    let shelf: [StudioShelfItem]
    let inbox: [StudioInboxEntry]
    /// The files the host keeps a preview of.
    let previews: Set<String>
    /// What the agents asked the person to make, still open, oldest first.
    let needs: [StudioNeed]
    /// The film's agents' names, by id.
    let agentNames: [String: String]
    /// The film's agents, as the Room lists them.
    let agents: [StudioAgent]
    /// The Room's conversation with each agent Studio runs, by agent id, oldest first.
    let chats: [String: [StudioChatLine]]
    /// The Plan's pages, Start here first.
    let pages: [StudioPage]

    init?(_ raw: [String: Any]) {
        guard let id = raw["id"] as? String, StudioFilmsClient.isFilmID(id) else { return nil }
        self.id = id
        let view = raw["view"] as? [String: Any] ?? [:]
        title = StudioFilmsClient.text(raw["title"]) ?? StudioFilmsClient.text(view["title"]) ?? id
        computerName = StudioFilmsClient.text(raw["computer_name"]) ?? ""
        online = raw["online"] as? Bool ?? false
        onHost = StudioFilmsClient.text(raw["computer"]) == StudioFilmsClient.hostComputer
        updatedStamp = PagesClient.date(raw["updated"])?.timeIntervalSince1970
        let cuts = view["cuts"] as? [String: Any] ?? [:]
        working = StudioCut(cuts["working"])
        approved = StudioCut(cuts["approved"])
        changes = ((view["changes"] as? [[String: Any]]) ?? []).compactMap(StudioChange.init)
        shelf = ((view["shelf"] as? [[String: Any]]) ?? []).compactMap(StudioShelfItem.init)
            .sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
        inbox = ((raw["inbox"] as? [[String: Any]]) ?? []).compactMap(StudioInboxEntry.init)
        previews = Set(((raw["previews"] as? [String: Any]) ?? [:]).keys)
        needs = ((view["needs"] as? [[String: Any]]) ?? []).compactMap(StudioNeed.init).filter(\.open)
            .sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
        var names: [String: String] = [:]
        for agent in (view["agents"] as? [[String: Any]]) ?? [] {
            if let id = agent["id"] as? String, let name = StudioFilmsClient.text(agent["name"]) { names[id] = name }
        }
        agentNames = names
        let filmTitle = title
        agents = ((view["agents"] as? [[String: Any]]) ?? []).compactMap { StudioAgent($0, film: filmTitle) }
        var lines: [String: [StudioChatLine]] = [:]
        for (agent, raw) in (view["chats"] as? [String: Any]) ?? [:] {
            lines[agent] = ((raw as? [[String: Any]]) ?? []).compactMap(StudioChatLine.init)
        }
        chats = lines
        pages = ((view["pages"] as? [[String: Any]]) ?? []).compactMap(StudioPage.init)
    }

    /// The name of the agent `id`, else the id as Studio sent it.
    func agentName(_ id: String) -> String {
        agentNames[id] ?? id
    }

    /// Your changes not sent yet, oldest first, as Studio lists them.
    var drafts: [StudioChange] {
        changes.filter(\.isDraft).sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
    }

    /// The poster kept for a render file (`posters/<file>.jpg`).
    static func posterKey(_ file: String) -> String {
        "posters/\(file).jpg"
    }
}

/// The notifier's film routes, for the dashboard on screen. A film is the
/// host's, not a profile's, so these carry no profile; only the host's
/// owner reaches them.
struct StudioFilmsClient {
    static let capability = "studio-films"
    static let path = "/api/plugins/conduit_push/studio/films"
    /// The largest preview the host keeps (studio_store.py's MAX_PREVIEW_BYTES).
    static let maxPreviewBytes = 256 * 1024 * 1024

    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]
    /// Downloads a dashboard path into a file of its own; the caller removes it.
    typealias Download = @MainActor (_ path: String, _ filename: String, _ maxBytes: Int) async throws -> URL
    /// Sends a file on disk whole as a POST's body, answered with JSON.
    typealias Upload = @MainActor (_ path: String, _ file: URL) async throws -> [String: Any]
    /// The largest file the host takes from the phone (studio_store.py's MAX_BLOB_BYTES).
    static let maxUploadBytes = 1024 * 1024 * 1024
    /// The most an act may take as JSON: the host refuses one past 64 KB
    /// (studio_store.py's MAX_ACT_BYTES), so the phone stops short of it.
    static let maxActBytes = 60 * 1024

    /// Whether `act` is small enough for the film's inbox.
    static func fits(_ act: [String: Any]) -> Bool {
        actBytes(act) <= maxActBytes
    }

    /// The size of `act` as it goes, as JSON; one that can't go as JSON is past any limit.
    static func actBytes(_ act: [String: Any]) -> Int {
        guard let data = try? JSONSerialization.data(withJSONObject: act) else { return Int.max }
        return data.count
    }

    enum Failure: Error, Equatable {
        case malformed
        /// The film or the preview is gone from the host (404).
        case gone
        /// This Hermes keeps no films (a hosted one), or the phone isn't its owner (403).
        case refused(String?)
        /// The film's inbox is full, the act too large or another computer has the film (409, 413, 429).
        case full(String?)
    }

    /// A dashboard path as an asset that plays while it arrives (range
    /// requests); nil when the route sends files only whole.
    typealias Stream = @MainActor (_ path: String, _ filename: String) async throws -> AVURLAsset?

    let request: Request
    let download: Download
    var upload: Upload = { _, _ in throw DashboardTicketBridgeError.notReady }
    var stream: Stream = { _, _ in nil }

    @MainActor
    func list() async throws -> [StudioFilmSummary] {
        let answer = try await send(Self.path, "GET")
        guard Self.isOK(answer), let rows = answer["films"] as? [[String: Any]] else { throw Failure.malformed }
        return rows.compactMap(StudioFilmSummary.init)
    }

    @MainActor
    func film(_ id: String) async throws -> StudioFilm {
        let answer = try await send(route(id), "GET")
        guard Self.isOK(answer), let film = StudioFilm(answer["film"] as? [String: Any] ?? [:]) else {
            throw Failure.malformed
        }
        return film
    }

    /// Sends what the person did, as Studio's own window says it (`op` and its fields), into the film's inbox.
    @MainActor
    @discardableResult
    func act(_ id: String, _ act: [String: Any], seen: Double?) async throws -> StudioInboxEntry? {
        var body: [String: Any] = ["act": act]
        if let seen { body["seen"] = seen }
        let answer = try await send(route(id, "act"), "POST", body)
        guard Self.isOK(answer) else { throw Failure.malformed }
        return (answer["entry"] as? [String: Any]).flatMap(StudioInboxEntry.init)
    }

    /// Takes back an entry the computer hasn't done yet; false when it already has.
    @MainActor
    func withdraw(_ id: String, entry: String) async throws -> Bool {
        let answer = try await send(route(id, "inbox", entry), "DELETE")
        guard Self.isOK(answer) else { throw Failure.malformed }
        return answer["withdrawn"] as? Bool ?? false
    }

    /// The preview of the film's file `file`, downloaded into a file of its own.
    @MainActor
    func preview(_ id: String, file: String) async throws -> URL {
        guard let encoded = DashboardPath.encodedQueryComponent(file) else { throw Failure.malformed }
        do {
            return try await download(route(id, "preview") + "?f=" + encoded, Self.previewName(file), Self.maxPreviewBytes)
        } catch DashboardTicketBridgeError.http(let status, _) where status == 404 {
            throw Failure.gone
        }
    }

    /// The name a preview plays or is kept under. A clip's preview is an
    /// MP4 and a sound's an M4A whatever the file itself is (media.ts's
    /// PROXY_EXT), and the player goes by the name of a file on the phone.
    static func previewName(_ file: String) -> String {
        let name = (file as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        guard !stem.isEmpty else { return name.isEmpty ? "preview" : name }
        switch StudioShelfItem.media("", file: file) {
        case "video": return stem + ".mp4"
        case "audio": return stem + ".m4a"
        default: return name
        }
    }

    /// The film's video or sound `file`, playing as it arrives: the host's
    /// preview of it when `preview`, else (a film on the host) the file
    /// itself at full quality from Studio's engine (`/studio/films/{film}/file`).
    /// Nil when the route sends files only whole; throws `gone` for none.
    @MainActor
    func stream(_ id: String, file: String, preview: Bool) async throws -> AVURLAsset? {
        guard let encoded = DashboardPath.encodedQueryComponent(file) else { throw Failure.malformed }
        // The preview is an MP4 or an M4A whatever the file is.
        let name = preview ? Self.previewName(file) : (file as NSString).lastPathComponent
        do {
            return try await stream(route(id, preview ? "preview" : "file") + "?f=" + encoded, name.isEmpty ? "media" : name)
        } catch DashboardTicketBridgeError.http(let status, _) where status == 404 || status == 410 {
            throw Failure.gone
        }
    }

    /// Whether Studio's engine on the host serves `file` itself: one of the
    /// film's folders it plays from (studio_engine.py's FILE_DIRS).
    static func isHostFile(_ file: String) -> Bool {
        let parts = file.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, let top = parts.first,
              ["cuts", "renders", "shelf", "frames"].contains(String(top)) else { return false }
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Whether the phone's player opens `file` as it is (a WebM or MKV
    /// master doesn't), so a film on the host can play it without a preview.
    static func playsOnPhone(_ file: String) -> Bool {
        DashboardStreamLoader.playsOnPhone(file)
    }

    /// A file of the person's own for the film's Shelf, as theirs (for the
    /// need `need` when it fills one): it waits in the inbox for the computer.
    @MainActor
    @discardableResult
    func add(_ id: String, file: URL, name: String, need: String?) async throws -> StudioInboxEntry? {
        guard let encodedName = DashboardPath.encodedQueryComponent(name) else { throw Failure.malformed }
        var path = route(id, "upload") + "?name=" + encodedName
        if let need, let encoded = DashboardPath.encodedQueryComponent(need) { path += "&need=" + encoded }
        let answer = try await refusals { try await upload(path, file) }
        guard Self.isOK(answer) else { throw Failure.malformed }
        return (answer["entry"] as? [String: Any]).flatMap(StudioInboxEntry.init)
    }

    /// The request, with the host's refusals told apart from other failures.
    @MainActor
    private func send(_ path: String, _ method: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        try await refusals { try await request(path, method, body) }
    }

    @MainActor
    private func refusals(_ go: @MainActor () async throws -> [String: Any]) async throws -> [String: Any] {
        do {
            return try await go()
        } catch DashboardTicketBridgeError.http(let status, _) where status == 404 || status == 410 {
            throw Failure.gone
        } catch DashboardTicketBridgeError.http(let status, let detail) where status == 403 {
            throw Failure.refused(detail)
        } catch DashboardTicketBridgeError.http(let status, let detail) where status == 409 || status == 413 || status == 429 {
            throw Failure.full(detail)
        }
    }

    /// `/studio/films`, or a film's route under it.
    func route(_ id: String, _ parts: String...) -> String {
        var path = Self.path
        for part in [id] + parts {
            path += "/" + (part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? part)
        }
        return path
    }

    private static func isOK(_ answer: [String: Any]) -> Bool {
        answer["ok"] as? Bool ?? true
    }

    /// The computer Studio's engine on the Hermes host is to the plugin: a film a bot makes there lives there.
    static let hostComputer = "hermes-host"

    /// The host's film ids (studio_store.py's ID_RE).
    static func isFilmID(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9_-]{8,64}$"#, options: .regularExpression) != nil
    }

    /// A string with something in it, trimmed.
    static func text(_ raw: Any?) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }

    // MARK: - What the phone sends, as Studio's window says it

    /// A note on the Working Cut at `frame`, among Your changes until sent.
    static func noteOnCut(_ cut: StudioCut, frame: Int, text: String) -> [String: Any] {
        var act: [String: Any] = ["op": "change", "where": "cut", "cut": "working", "frame": frame,
                                  "kind": "change", "text": text, "now": false]
        if let key = cut.key { act["cutKey"] = key }
        return act
    }

    /// Sends every change not sent yet to `agent`; with none named, Studio picks one.
    static func submitAll(to agent: StudioAgent?) -> [String: Any] {
        ["op": "submit", "ids": NSNull(), "to": agent.map { $0.id as Any } ?? NSNull()]
    }

    static func removeChange(_ id: String) -> [String: Any] {
        ["op": "change-remove", "id": id]
    }

    static func approveCut(_ cut: StudioCut) -> [String: Any] {
        var act: [String: Any] = ["op": "approve-cut"]
        if let key = cut.key { act["key"] = key }
        return act
    }

    static func approveAsset(_ id: String) -> [String: Any] {
        ["op": "approve-asset", "id": id]
    }

    /// The person's edit of a Plan page; `base` is the text they opened, so
    /// Studio refuses it when the page changed since.
    static func savePage(_ page: StudioPage, text: String) -> [String: Any] {
        ["op": "page-save", "name": page.name, "text": text, "base": page.text]
    }

    /// The person's words to an agent Studio runs, in the Room.
    static func say(_ agent: StudioAgent, text: String) -> [String: Any] {
        // whole: one too long for the film is refused before it goes (fits), never cut
        ["op": "chat-say", "agent": agent.id, "text": text.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    static func declineAsset(_ id: String, why: String) -> [String: Any] {
        var act: [String: Any] = ["op": "decline-asset", "id": id]
        let why = why.trimmingCharacters(in: .whitespacesAndNewlines)
        if !why.isEmpty { act["why"] = String(why.prefix(2000)) }
        return act
    }
}
