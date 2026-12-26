import Foundation

/// Guest access stage 3's limits and shapes, as the owner's plugin has them
/// (hermes-conduit-notifier guest_protocol.py). The desktop's twin is
/// `src/shared/guestFiles.ts`.
enum GuestFilesProtocol {
    static let chunkBytes = 98_304
    static let maxFileBytes = 16_777_216
    static let maxFilesPerSend = 10
    static let fileWindow = 16
    /// The most missing-picture placeholders a message shows, as the page reads them.
    static let maxMissingPictures = 64
    /// The owner keeps an unfinished upload this long (guest_files INCOMING_TTL_S).
    static let uploadTTL: TimeInterval = 24 * 60 * 60

    /// An upload id: the UTC day, a dash, then 32 random lowercase hex.
    static func newUploadID(now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        let day = String(format: "%04d%02d%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
        var generator = SystemRandomNumberGenerator()
        let hex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        return day + "-" + hex
    }

    /// The pictures the owner hands the model as they are; any other kind goes as JPEG.
    static let pictureExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif"]

    /// How many chunks a file of `size` bytes goes in: at least one.
    static func chunkCount(size: Int) -> Int {
        max(1, (size + chunkBytes - 1) / chunkBytes)
    }

    static func isUploadID(_ text: String) -> Bool {
        RoomEnvelope.matches(text, "^[0-9]{8}-[0-9a-f]{32}$")
    }

    static func isOfferID(_ text: String) -> Bool {
        RoomEnvelope.matches(text, "^f\\.[0-9a-f]{32}$")
    }

    /// The longest name the owner takes, in UTF-8 bytes.
    static let maxNameBytes = 255

    /// A name the owner takes (the plugin's `room_files_link._name_ok`): 1 to 255 UTF-8 bytes, none
    /// of the slashes, colon, asterisk, question mark, quotes, backtick, angle brackets or bar, and no
    /// control characters, zero-width or bidi marks.
    static func isFileName(_ name: String) -> Bool {
        guard (1...maxNameBytes).contains(name.utf8.count), name != ".", name != ".." else { return false }
        return !name.unicodeScalars.contains(where: isBadScalar)
    }

    /// A name made safe to send and to keep on disk: bad characters become `_`, and a name past
    /// 255 UTF-8 bytes is cut at the end of its stem, keeping its extension.
    static func safeName(_ name: String) -> String {
        let cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { isBadScalar($0) ? "_" : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = fit(cleaned)
        return cut.isEmpty || cut == "." || cut == ".." ? "file" : cut
    }

    private static func fit(_ name: String) -> String {
        guard name.utf8.count > maxNameBytes else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = !ext.isEmpty && ext.utf8.count <= 16 ? "." + ext : ""
        var stem = suffix.isEmpty ? name : String(name.dropLast(suffix.count))
        while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > maxNameBytes { stem.removeLast() }
        return stem + suffix
    }

    private static func isBadScalar(_ scalar: Unicode.Scalar) -> Bool {
        if "\\/:*?\"'`<>|".unicodeScalars.contains(scalar) { return true }
        if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return true }
        return [0x061C, 0x2028, 0x2029].contains(scalar.value) || (0x200B...0x200F).contains(scalar.value)
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    /// A file's kind by its name, as the owner sorts offers.
    static func kind(ofName name: String) -> GuestFile.Kind {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif"].contains(ext) { return .image }
        if ["m4a", "mp3", "wav", "aac", "ogg", "oga", "opus", "flac", "caf"].contains(ext) { return .audio }
        if ["mp4", "mov", "m4v", "webm"].contains(ext) { return .video }
        return .file
    }
}

/// A file the owner offers a guest: a reply's picture or file, a past chat's, a bot's picture.
struct GuestFile: Codable, Equatable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case image, audio, video, file
    }

    var id: String { offer }
    let offer: String
    let name: String
    let size: Int
    let mime: String
    let kind: Kind

    init(offer: String, name: String, size: Int, mime: String, kind: Kind) {
        self.offer = offer
        self.name = name
        self.size = size
        self.mime = mime
        self.kind = kind
    }

    /// A row of a page message's or a done's `files`; nil for one that doesn't read.
    init?(json: GuestJSON) {
        guard let offer = json["file"]?.string, GuestFilesProtocol.isOfferID(offer),
              // A bot's file keeps its own name ("Eric's chart?.png"); only the copy kept here is cleaned.
              let name = json["name"]?.string, (1...1024).contains(name.utf8.count),
              let size = json["size"]?.int, size >= 0, size <= GuestFilesProtocol.maxFileBytes else { return nil }
        self.init(offer: offer, name: name, size: size, mime: json["mime"]?.string ?? "application/octet-stream",
                  kind: json["kind"]?.string.flatMap(Kind.init(rawValue:)) ?? GuestFilesProtocol.kind(ofName: name))
    }

    static func rows(_ value: GuestJSON?) -> [GuestFile] {
        (value?.array ?? []).compactMap(GuestFile.init(json:))
    }
}

/// The cards a reply showed: `{cards?, layout?, next?, markdown?}`, read by the app's own card views.
struct GuestCards: Equatable, Sendable, Codable {
    let raw: GuestJSON

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let json = try? GuestJSON.parse(Data(text.utf8)), let cards = GuestCards(json) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "cards"))
        }
        self = cards
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw.text())
    }

    init?(_ value: GuestJSON?) {
        guard let value, value.isObject else { return nil }
        let cards = value["cards"]?.array ?? []
        let markdown = value["markdown"]?.string ?? ""
        let next = value["next"]?.array?.compactMap(\.string) ?? []
        guard !cards.isEmpty || !markdown.isEmpty || !next.isEmpty else { return nil }
        raw = value
    }

    var richCards: [RichCard] {
        guard let cards = raw["cards"],
              let any = try? JSONSerialization.jsonObject(with: cards.encoded(), options: [.fragmentsAllowed]) else { return [] }
        return RichCard.cards(raw: any)
    }

    var markdown: String? { raw["markdown"]?.string.flatMap { $0.isEmpty ? nil : $0 } }

    /// Follow-ups the reply offered, sent as the guest's own messages.
    var next: [String] { raw["next"]?.array?.compactMap(\.string).filter { !$0.isEmpty } ?? [] }
}

/// A staged upload a send names once the owner holds it whole.
struct GuestUploadRef: Codable, Equatable, Hashable, Sendable {
    let upload: String
    let name: String
}

/// A voice message: its upload, and the words this device heard, when it heard them all.
struct GuestVoiceRef: Codable, Equatable, Hashable, Sendable {
    let upload: String
    let name: String
    let words: String?
}

/// What the owner holds of an upload.
enum GuestAttachState: Equatable, Sendable {
    case stored(size: Int, name: String)
    case missing([Int])
}

/// A `guest.file` answer's head: the offer's name, size, type and digest, and the window it starts.
struct GuestFileHead: Equatable, Sendable {
    let offer: String
    let name: String
    let size: Int
    let mime: String
    let sha256: String
    let of: Int
    let from: Int
}
