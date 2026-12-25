//
//  ConduitBackground.swift
//  Conduit
//
//  Settings > Appearance > Window background (issue 3792, desktop#1265):
//  what's behind Conduit's screens on this device. Glow is the look Conduit
//  has always had (the profile's glow color); Picture, Solid and Gradient
//  replace it. The Everywhere pick shows behind every bot; a bot can keep
//  its own (per dashboard and profile), which shows wherever the glow would
//  take that bot's color: its chats, its Bot Chat, and the roots while it's
//  the profile in use. A room shows the Everywhere one.
//
//  The same choices, fields and ranges as Conduit for desktop
//  (desktop/src/renderer/src/state/background.ts), so the two apps work the
//  same way. Kept on this device, as the desktop keeps it on the computer: a
//  picture would have to travel to sync.
//
//  A solid or gradient that fails the readability check is only previewed
//  until the person applies it anyway or picks a safer shade; the pick
//  itself is never changed for them.
//

import Combine
import Foundation
import ImageIO
import SwiftUI
import UIKit

// MARK: The pick

struct ConduitBackground: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case glow, picture, solid, gradient
    }

    enum Mode: String, Codable, CaseIterable, Sendable {
        case dark, light
    }

    struct SolidPick: Codable, Equatable, Sendable {
        var color: String
        /// "Apply anyway" was used on a pick that doesn't read. Cleared by any change to the pick.
        var acceptedLowContrast = false

        init(color: String, acceptedLowContrast: Bool = false) {
            self.color = color
            self.acceptedLowContrast = acceptedLowContrast
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            color = (try? container.decode(String.self, forKey: .color)) ?? ""
            acceptedLowContrast = (try? container.decode(Bool.self, forKey: .acceptedLowContrast)) ?? false
        }
    }

    struct GradientPick: Codable, Equatable, Sendable {
        var from: String
        var to: String
        /// CSS degrees, 0 to 360: 0 runs bottom to top, 90 left to right.
        var angle: Double
        var acceptedLowContrast = false

        init(from: String, to: String, angle: Double, acceptedLowContrast: Bool = false) {
            self.from = from
            self.to = to
            self.angle = angle
            self.acceptedLowContrast = acceptedLowContrast
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            from = (try? container.decode(String.self, forKey: .from)) ?? ""
            to = (try? container.decode(String.self, forKey: .to)) ?? ""
            angle = (try? container.decode(Double.self, forKey: .angle)) ?? 135
            acceptedLowContrast = (try? container.decode(Bool.self, forKey: .acceptedLowContrast)) ?? false
        }
    }

    struct PicturePick: Codable, Equatable, Sendable {
        /// How far the picture fades toward the screen's own ground, in percent (30 to 90).
        var dim: Double = 70
        /// Blur in points (0 to 40).
        var blur: Double = 8
        /// Which stored copy: 0 for none, else the pick's time, so each copy has a name of its own.
        var v: Int = 0
        var name: String = ""
        var width: Int = 0
        var height: Int = 0
        /// The brightest and darkest areas of the stored copy, for the readability check.
        var bright: String = "#808080"
        var dark: String = "#808080"

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            dim = (try? container.decode(Double.self, forKey: .dim)) ?? 70
            blur = (try? container.decode(Double.self, forKey: .blur)) ?? 8
            v = (try? container.decode(Int.self, forKey: .v)) ?? 0
            name = (try? container.decode(String.self, forKey: .name)) ?? ""
            width = (try? container.decode(Int.self, forKey: .width)) ?? 0
            height = (try? container.decode(Int.self, forKey: .height)) ?? 0
            bright = (try? container.decode(String.self, forKey: .bright)) ?? "#808080"
            dark = (try? container.decode(String.self, forKey: .dark)) ?? "#808080"
        }
    }

    var kind: Kind = .glow
    var solid: [Mode: SolidPick] = ConduitBackground.defaultSolid
    var gradient: [Mode: GradientPick] = ConduitBackground.defaultGradient
    var picture = PicturePick()

    static let dimRange: ClosedRange<Double> = 30...90
    static let blurRange: ClosedRange<Double> = 0...40

    static let defaultSolid: [Mode: SolidPick] = [
        .dark: SolidPick(color: "#1D2540"),
        .light: SolidPick(color: "#E9EDF7")
    ]
    static let defaultGradient: [Mode: GradientPick] = [
        .dark: GradientPick(from: "#2A1F4D", to: "#1C3D5A", angle: 135),
        .light: GradientPick(from: "#D7E6FF", to: "#FFE3EC", angle: 135)
    ]
    static let glow = ConduitBackground()

    func solidPick(_ mode: Mode) -> SolidPick { solid[mode] ?? Self.defaultSolid[mode]! }
    func gradientPick(_ mode: Mode) -> GradientPick { gradient[mode] ?? Self.defaultGradient[mode]! }

    // Stored as the desktop stores it: modes as keys, hex colors upper-cased.
    private enum CodingKeys: String, CodingKey { case kind, solid, gradient, picture }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? container.decode(Kind.self, forKey: .kind)) ?? .glow
        let solids = (try? container.decode([String: SolidPick].self, forKey: .solid)) ?? [:]
        let gradients = (try? container.decode([String: GradientPick].self, forKey: .gradient)) ?? [:]
        for mode in Mode.allCases {
            if let pick = solids[mode.rawValue] { solid[mode] = pick }
            if let pick = gradients[mode.rawValue] { gradient[mode] = pick }
        }
        picture = (try? container.decode(PicturePick.self, forKey: .picture)) ?? PicturePick()
        self = normalized()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(Dictionary(uniqueKeysWithValues: Mode.allCases.map { ($0.rawValue, solidPick($0)) }), forKey: .solid)
        try container.encode(Dictionary(uniqueKeysWithValues: Mode.allCases.map { ($0.rawValue, gradientPick($0)) }), forKey: .gradient)
        try container.encode(picture, forKey: .picture)
    }

    /// Bad colors take their defaults, numbers are held to their ranges, and an
    /// "Apply anyway" left from a color that didn't read is dropped once it does.
    func normalized() -> ConduitBackground {
        var out = self
        for mode in Mode.allCases {
            var s = solidPick(mode)
            s.color = Self.hex(s.color) ?? Self.defaultSolid[mode]!.color
            if s.acceptedLowContrast, ConduitBackgroundReadability.solid(s.color, mode).reads { s.acceptedLowContrast = false }
            out.solid[mode] = s
            var g = gradientPick(mode)
            g.from = Self.hex(g.from) ?? Self.defaultGradient[mode]!.from
            g.to = Self.hex(g.to) ?? Self.defaultGradient[mode]!.to
            g.angle = g.angle.isFinite ? min(max(g.angle.rounded(), 0), 360) : 135
            if g.acceptedLowContrast, ConduitBackgroundReadability.gradient(g.from, g.to, mode).reads { g.acceptedLowContrast = false }
            out.gradient[mode] = g
        }
        out.picture.dim = picture.dim.isFinite ? min(max(picture.dim.rounded(), Self.dimRange.lowerBound), Self.dimRange.upperBound) : 70
        out.picture.blur = picture.blur.isFinite ? min(max(picture.blur.rounded(), Self.blurRange.lowerBound), Self.blurRange.upperBound) : 8
        out.picture.v = max(0, picture.v)
        out.picture.name = String(picture.name.prefix(255))
        out.picture.bright = Self.hex(picture.bright) ?? "#808080"
        out.picture.dark = Self.hex(picture.dark) ?? "#808080"
        return out
    }

    /// "#RRGGBB" upper-cased, or nil for anything else.
    static func hex(_ value: String) -> String? {
        guard value.count == 7, value.hasPrefix("#"), value.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return value.uppercased()
    }

    // MARK: Edits (each clears the pick's "Apply anyway" when it changes the pick)

    mutating func setSolid(_ mode: Mode, _ value: String) {
        guard let color = Self.hex(value), color != solidPick(mode).color else { return }
        solid[mode] = SolidPick(color: color)
    }

    mutating func setGradient(_ mode: Mode, from: String? = nil, to: String? = nil, angle: Double? = nil) {
        let now = gradientPick(mode)
        let next = GradientPick(
            from: from.flatMap(Self.hex) ?? now.from,
            to: to.flatMap(Self.hex) ?? now.to,
            angle: angle.map { min(max($0.rounded(), 0), 360) } ?? now.angle
        )
        guard next.from != now.from || next.to != now.to || next.angle != now.angle else { return }
        gradient[mode] = next
    }

    mutating func swapGradient(_ mode: Mode) {
        let now = gradientPick(mode)
        setGradient(mode, from: now.to, to: now.from)
    }

    /// The stored background with no picture: back to glow if the picture was what showed.
    func withoutPicture() -> ConduitBackground {
        var out = self
        if out.kind == .picture { out.kind = .glow }
        out.picture = PicturePick()
        return out
    }

    // MARK: Reading it

    /// How the pick reads in `mode`: nil for glow, and for a picture not yet chosen.
    func readability(_ mode: Mode) -> ConduitBackgroundReadability? {
        switch kind {
        case .solid: return ConduitBackgroundReadability.solid(solidPick(mode).color, mode)
        case .gradient: return ConduitBackgroundReadability.gradient(gradientPick(mode).from, gradientPick(mode).to, mode)
        case .picture: return picture.v > 0 ? ConduitBackgroundReadability.picture(picture, dim: picture.dim, mode) : nil
        case .glow: return nil
        }
    }

    /// Whether the pick is drawn in `mode`. A solid or gradient is drawn when it
    /// reads, or "Apply anyway" kept it, and is otherwise only previewed. A chosen
    /// picture is always drawn, as on the desktop: Dim and the check guide it.
    func isApplied(_ mode: Mode) -> Bool {
        guard let read = readability(mode) else { return false }
        switch kind {
        case .picture: return true
        case .solid: return read.reads || solidPick(mode).acceptedLowContrast
        case .gradient: return read.reads || gradientPick(mode).acceptedLowContrast
        case .glow: return false
        }
    }

    mutating func applyAnyway(_ mode: Mode) {
        let unreadable = !(readability(mode)?.reads ?? true)
        switch kind {
        case .solid: solid[mode]?.acceptedLowContrast = unreadable
        case .gradient: gradient[mode]?.acceptedLowContrast = unreadable
        default: break
        }
    }

    /// What "Use a safer shade" would change the pick to; nil for glow and picture.
    func saferPick(_ mode: Mode) -> (colors: [String], read: ConduitBackgroundReadability)? {
        switch kind {
        case .solid:
            let safe = ConduitBackgroundReadability.saferShade(solidPick(mode).color, mode)
            return ([safe], ConduitBackgroundReadability.solid(safe, mode))
        case .gradient:
            let pick = gradientPick(mode)
            let safe = ConduitBackgroundReadability.saferGradient(pick.from, pick.to, mode)
            return ([safe.from, safe.to], ConduitBackgroundReadability.gradient(safe.from, safe.to, mode))
        default:
            return nil
        }
    }

    mutating func applySaferShade(_ mode: Mode) {
        guard let safe = saferPick(mode) else { return }
        if kind == .solid { setSolid(mode, safe.colors[0]) } else { setGradient(mode, from: safe.colors[0], to: safe.colors[1]) }
    }
}

// MARK: Readability

/// The readability check: the contrast of Conduit's text and secondary text
/// against what a background puts behind it, in the mode it's drawn in. A
/// solid is one color; a gradient is its worst sampled stop; a picture is its
/// brightest area under light text and its darkest under dark text, once
/// dimmed. Text needs 4.5:1 (WCAG AA). Secondary text is the system's
/// secondary label, which itself reaches only about 3.3:1 on Conduit's own
/// light backdrop, so it's held to 3:1, as Conduit's own look is. Easy to
/// read when both pass, Too hard when text is under 3:1, Harder between.
struct ConduitBackgroundReadability: Equatable {
    typealias RGB = CustomAccentColor.RGB
    enum Level: Equatable { case ok, amber, red }

    let text: Double
    let secondary: Double

    static let textNeeds = 4.5
    static let secondaryNeeds = 3.0

    /// How close the weaker of the two comes to what it needs: 1 and over reads.
    var score: Double { min(text / Self.textNeeds, secondary / Self.secondaryNeeds) }
    var reads: Bool { score >= 1 }
    var level: Level { reads ? .ok : (score >= 3 / Self.textNeeds ? .amber : .red) }
    var weakestIsSecondary: Bool { secondary / Self.secondaryNeeds <= text / Self.textNeeds }

    /// The screen's own ground in each mode (`ConduitBackdrop.base`): what a picture is dimmed toward.
    static func ground(_ mode: ConduitBackground.Mode) -> RGB {
        mode == .dark ? CustomAccentColor.darkBackdrop : CustomAccentColor.lightBackdrop
    }

    /// The label colors (UIColor.label and .secondaryLabel), with their alpha: secondary is laid over the ground.
    static func ink(_ mode: ConduitBackground.Mode) -> (text: (RGB, Double), secondary: (RGB, Double)) {
        mode == .dark
            ? ((RGB(red: 1, green: 1, blue: 1), 1), (RGB(red: 235 / 255, green: 235 / 255, blue: 245 / 255), 0.6))
            : ((RGB(red: 0, green: 0, blue: 0), 1), (RGB(red: 60 / 255, green: 60 / 255, blue: 67 / 255), 0.6))
    }

    private static func over(_ ink: (RGB, Double), _ ground: RGB) -> RGB {
        let (c, a) = ink
        return RGB(red: c.red * a + ground.red * (1 - a), green: c.green * a + ground.green * (1 - a), blue: c.blue * a + ground.blue * (1 - a))
    }

    /// The lowest contrast of text and secondary text over each of `grounds`.
    static func of(_ grounds: [RGB], _ mode: ConduitBackground.Mode) -> ConduitBackgroundReadability {
        let colors = ink(mode)
        var text = Double.infinity
        var secondary = Double.infinity
        for ground in grounds {
            text = min(text, CustomAccentColor.contrast(over(colors.text, ground), ground))
            secondary = min(secondary, CustomAccentColor.contrast(over(colors.secondary, ground), ground))
        }
        return ConduitBackgroundReadability(text: text, secondary: secondary)
    }

    static func rgb(_ hex: String) -> RGB {
        guard let value = UInt32(hex.dropFirst(), radix: 16) else { return RGB(red: 0.5, green: 0.5, blue: 0.5) }
        return RGB(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    static func hex(_ color: RGB) -> String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(color.red), byte(color.green), byte(color.blue))
    }

    /// A gradient's stops as it's drawn (straight sRGB between the two colors), the ends included.
    static func stops(_ from: RGB, _ to: RGB, count: Int = 101) -> [RGB] {
        (0..<count).map { i in
            let at = Double(i) / Double(count - 1)
            return RGB(red: from.red + (to.red - from.red) * at, green: from.green + (to.green - from.green) * at, blue: from.blue + (to.blue - from.blue) * at)
        }
    }

    static func solid(_ color: String, _ mode: ConduitBackground.Mode) -> ConduitBackgroundReadability { of([rgb(color)], mode) }

    static func gradient(_ from: String, _ to: String, _ mode: ConduitBackground.Mode) -> ConduitBackgroundReadability {
        of(stops(rgb(from), rgb(to)), mode)
    }

    /// The picture's hardest area after `dim` percent of the ground is laid over it, as "#RRGGBB".
    static func pictureGround(_ picture: ConduitBackground.PicturePick, dim: Double, _ mode: ConduitBackground.Mode) -> String {
        let area = rgb(mode == .dark ? picture.bright : picture.dark)
        let base = ground(mode)
        let at = dim / 100
        return hex(RGB(red: area.red * (1 - at) + base.red * at, green: area.green * (1 - at) + base.green * at, blue: area.blue * (1 - at) + base.blue * at))
    }

    static func picture(_ picture: ConduitBackground.PicturePick, dim: Double, _ mode: ConduitBackground.Mode) -> ConduitBackgroundReadability {
        solid(pictureGround(picture, dim: dim, mode), mode)
    }

    /// The least dim, from `from` up to the most allowed, at which a picture reads; nil when even that doesn't.
    static func dimToRead(_ picture: ConduitBackground.PicturePick, _ mode: ConduitBackground.Mode, from: Double) -> Double? {
        var dim = from.rounded()
        while dim <= ConduitBackground.dimRange.upperBound {
            if self.picture(picture, dim: dim, mode).reads { return dim }
            dim += 1
        }
        return nil
    }

    private static func readsAsStored(_ mode: ConduitBackground.Mode) -> (RGB) -> Bool {
        { solid(hex($0), mode).reads }
    }

    /// `color` with its lightness moved, away from the text's, until it reads. White and black both read, so it ends.
    static func saferShade(_ color: String, _ mode: ConduitBackground.Mode) -> String {
        hex(CustomAccentColor.adjusted(rgb(color), lighter: mode == .light, until: readsAsStored(mode)))
    }

    /// A gradient's two colors, each made to read, then both moved on together until the worst stop between them reads too.
    static func saferGradient(_ from: String, _ to: String, _ mode: ConduitBackground.Mode) -> (from: String, to: String) {
        let ends = [from, to].map { rgb(saferShade($0, mode)) }
        var by = 0.0
        while by <= 1 {
            let pair = ends.map { color -> String in
                let (h, s, l) = CustomAccentColor.hsl(color)
                return hex(CustomAccentColor.rgb(hue: h, saturation: s, lightness: min(max(l + (mode == .light ? by : -by), 0), 1)))
            }
            if gradient(pair[0], pair[1], mode).reads { return (pair[0], pair[1]) }
            by += 0.005
        }
        return mode == .light ? ("#FFFFFF", "#FFFFFF") : ("#000000", "#000000")
    }

    /// A gradient preset: a pair of colors for each mode.
    struct Preset: Identifiable {
        let id: String
        let title: LocalizedStringKey
        let dark: (String, String)
        let light: (String, String)
    }

    /// The gradient presets; every one reads in its mode.
    static let presets: [Preset] = [
        Preset(id: "dusk", title: "Dusk", dark: ("#2A1F4D", "#1C3D5A"), light: ("#D7E6FF", "#FFE3EC")),
        Preset(id: "deepSea", title: "Deep sea", dark: ("#0F2C44", "#14505C"), light: ("#D4EEF5", "#E3F1FF")),
        Preset(id: "forest", title: "Forest", dark: ("#14301F", "#2B4A2E"), light: ("#DDF0DC", "#F2F7DA")),
        Preset(id: "plum", title: "Plum", dark: ("#3A1F3F", "#5A2A4A"), light: ("#EBD9F2", "#FBE0EC")),
        Preset(id: "slate", title: "Slate", dark: ("#23272F", "#3A4252"), light: ("#E2E6EE", "#F3F4F8"))
    ]

    /// Solid shades that read in each mode.
    static let safeShades: [ConduitBackground.Mode: [String]] = [
        .dark: ["#0B0D12", "#1D2540", "#2A1F4D", "#173324", "#3A1F2B", "#1F2A5A"],
        .light: ["#F5F5F7", "#E9EDF7", "#EFE9F8", "#E6F2EA", "#F8EAEA", "#EAF0FF"]
    ]

    /// A ratio as shown: cut, not rounded, to one decimal, so "4.5" is never shown for 4.46.
    static func show(_ ratio: Double) -> String {
        String(format: "%.1f", (ratio * 10 + 1e-9).rounded(.down) / 10)
    }
}

// MARK: Whose background

/// The bot a screen shows the background of: its dashboard and profile. None shows the Everywhere one.
struct ConduitBackgroundOwner: Hashable, Sendable {
    let dashboard: String
    let profile: String

    init?(dashboard: UUID?, profile: String?) {
        guard let dashboard, let profile, !profile.isEmpty else { return nil }
        self.dashboard = dashboard.uuidString
        self.profile = profile
    }
}

private struct ConduitBackgroundOwnerKey: EnvironmentKey {
    static let defaultValue: ConduitBackgroundOwner? = nil
}

extension EnvironmentValues {
    /// Whose window background the screens below show (the profile in use,
    /// or the open chat's bot); nil shows the Everywhere one.
    var conduitBackgroundOwner: ConduitBackgroundOwner? {
        get { self[ConduitBackgroundOwnerKey.self] }
        set { self[ConduitBackgroundOwnerKey.self] = newValue }
    }
}

// MARK: The store

/// The Everywhere pick, each bot's own, and their pictures' copies, kept on
/// this device. Main-actor isolated: every read and write is from views and
/// AppState.
@MainActor
final class ConduitBackgroundStore: ObservableObject {
    static let shared = ConduitBackgroundStore()

    static let everywhereKey = "conduit.background.v1"
    /// By dashboard id, then profile.
    static let botsKey = "conduit.background.bots.v1"

    /// The largest picture taken, as the desktop's.
    static let maxPictureBytes = 20 * 1024 * 1024
    /// The stored copy's longest side, in pixels.
    static let longSide: CGFloat = 2560

    @Published private(set) var everywhere: ConduitBackground
    @Published private(set) var bots: [String: [String: ConduitBackground]]

    private let defaults: UserDefaults
    /// False when a stored pick couldn't be read at launch: then nothing is swept, since the copies it names would look unnamed.
    private var picksRead = true
    private let folder: URL
    /// Decoded copies, by version; bounded, since a stored copy is up to 2560 px square (about 25 MB decoded).
    private let images: NSCache<NSNumber, UIImage> = {
        let cache = NSCache<NSNumber, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    /// A small copy of each picture a pick names, by version: about 60 KB
    /// decoded, so every one is kept, whatever the cache above lets go. It's
    /// what a screen draws while the picture itself is read: a chat pushed
    /// for a bot with its own picture came up on the flat ground first. Each
    /// has a file of its own beside the picture's, so the first screen of a
    /// launch has it too.
    private var smallCopies: [Int: UIImage] = [:]
    private var makingSmallCopies: Set<Int> = []
    /// A small copy's longest side, in pixels.
    static let smallSide: CGFloat = 160

    /// `defaults` and `folder` are test seams.
    init(defaults: UserDefaults = .standard, folder: URL? = nil) {
        self.defaults = defaults
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("background", isDirectory: true)
        let decoder = JSONDecoder()
        let storedEverywhere = defaults.data(forKey: Self.everywhereKey)
        let storedBots = defaults.data(forKey: Self.botsKey)
        let readEverywhere = storedEverywhere.flatMap { try? decoder.decode(ConduitBackground.self, from: $0) }
        let readBots = storedBots.flatMap { try? decoder.decode([String: [String: ConduitBackground]].self, from: $0) }
        everywhere = readEverywhere ?? .glow
        bots = readBots ?? [:]
        // Copies left by a removal that failed are swept at launch too, not only when Settings opens;
        picksRead = (storedEverywhere == nil || readEverywhere != nil) && (storedBots == nil || readBots != nil)
        sweepPictures()
        // A few KB each, read here so no screen is drawn before them; decoding the pictures themselves would take far longer.
        for v in namedPictures { smallCopies[v] = Self.decode(smallURL(v), longSide: Self.smallSide) }
        keepSmallCopies()
    }

    /// The bot's own pick, or nil when it shows the Everywhere one.
    func own(_ owner: ConduitBackgroundOwner?) -> ConduitBackground? {
        guard let owner else { return nil }
        return bots[owner.dashboard]?[owner.profile]
    }

    /// What a screen shows for `owner`: its own pick, else the Everywhere one.
    func shown(for owner: ConduitBackgroundOwner?) -> ConduitBackground {
        own(owner) ?? everywhere
    }

    /// The bots on `dashboard` that keep their own.
    func owners(on dashboard: UUID?) -> Set<String> {
        guard let dashboard else { return [] }
        return Set(bots[dashboard.uuidString].map { Array($0.keys) } ?? [])
    }

    func saveEverywhere(_ background: ConduitBackground) {
        everywhere = background
        if background == .glow { defaults.removeObject(forKey: Self.everywhereKey) }
        else if let data = try? JSONEncoder().encode(background) { defaults.set(data, forKey: Self.everywhereKey) }
        keepSmallCopies()
    }

    /// Keeps a bot's own pick, or with nil drops it so it shows the Everywhere one again.
    func save(_ background: ConduitBackground?, for owner: ConduitBackgroundOwner) {
        var all = bots
        var mine = all[owner.dashboard] ?? [:]
        mine[owner.profile] = background
        all[owner.dashboard] = mine.isEmpty ? nil : mine
        bots = all
        if all.isEmpty { defaults.removeObject(forKey: Self.botsKey) }
        else if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.botsKey) }
        keepSmallCopies()
    }

    /// Give a bot its own: the Everywhere pick as the start, its picture copied so the two change apart.
    func giveOwn(_ owner: ConduitBackgroundOwner) throws {
        var start = everywhere
        if start.picture.v > 0 {
            let v = freshVersion()
            try FileManager.default.copyItem(at: pictureURL(start.picture.v), to: pictureURL(v))
            // The same picture, so what's in memory of it serves the bot's own at once.
            if let image = images.object(forKey: NSNumber(value: start.picture.v)) { remember(image, v) }
            smallCopies[v] = smallCopies[start.picture.v]
            try? FileManager.default.copyItem(at: smallURL(start.picture.v), to: smallURL(v))
            start.picture.v = v
        }
        save(start, for: owner)
    }

    /// Reset, and a bot that was deleted: its pick goes, and its picture's copy with it.
    func forget(_ owner: ConduitBackgroundOwner) {
        guard let own = own(owner) else { return }
        removePicture(own.picture.v)
        save(nil, for: owner)
    }

    /// Every bot of a dashboard that's removed from this device.
    func forgetDashboard(_ dashboard: UUID) {
        for profile in bots[dashboard.uuidString].map({ Array($0.keys) }) ?? [] {
            if let owner = ConduitBackgroundOwner(dashboard: dashboard, profile: profile) { forget(owner) }
        }
    }

    // MARK: Pictures

    func pictureURL(_ v: Int) -> URL { folder.appendingPathComponent("picture-\(v).jpg") }

    private func smallURL(_ v: Int) -> URL { folder.appendingPathComponent("small-\(v).jpg") }

    private func freshVersion() -> Int {
        var v = Int(Date().timeIntervalSince1970 * 1000)
        while FileManager.default.fileExists(atPath: pictureURL(v).path) { v += 1 }
        return v
    }

    enum PictureRefusal: Error { case size, decode, write }

    /// Keeps a decoded copy of a picked picture (scaled down, re-encoded as JPEG) and gives its facts.
    func keepPicture(_ data: Data, name: String) throws -> ConduitBackground.PicturePick {
        guard data.count <= Self.maxPictureBytes else { throw PictureRefusal.size }
        // Decoded straight to the stored size (ImageIO, turned upright), so a large photo never decodes whole.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = (facts[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let pixelHeight = (facts[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              pixelWidth > 0, pixelHeight > 0 else { throw PictureRefusal.decode }
        let turned = [5, 6, 7, 8].contains((facts[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        let whole = turned ? CGSize(width: pixelHeight, height: pixelWidth) : CGSize(width: pixelWidth, height: pixelHeight)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(Self.longSide, max(whole.width, whole.height))
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw PictureRefusal.decode }
        let drawn = UIImage(cgImage: thumbnail)
        guard let jpeg = drawn.jpegData(compressionQuality: 0.9) else { throw PictureRefusal.decode }
        let v = freshVersion()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try jpeg.write(to: pictureURL(v), options: .atomic)
        } catch {
            throw PictureRefusal.write
        }
        remember(drawn, v)
        let areas = Self.areas(of: drawn)
        var pick = ConduitBackground.PicturePick()
        pick.v = v
        pick.name = name
        pick.width = Int(whole.width)
        pick.height = Int(whole.height)
        pick.bright = areas.bright
        pick.dark = areas.dark
        return pick
    }

    func removePicture(_ v: Int) {
        guard v > 0 else { return }
        images.removeObject(forKey: NSNumber(value: v))
        smallCopies[v] = nil
        unreadable.remove(v)
        try? FileManager.default.removeItem(at: pictureURL(v))
        try? FileManager.default.removeItem(at: smallURL(v))
    }

    func hasPicture(_ v: Int) -> Bool { v > 0 && FileManager.default.fileExists(atPath: pictureURL(v).path) }

    private func remember(_ image: UIImage, _ v: Int) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        images.setObject(image, forKey: NSNumber(value: v), cost: Int(pixels) * 4)
    }

    /// The stored copy when it's in memory. Otherwise its small copy, or nil
    /// before that's made, and the copy is read off the main actor, at the
    /// screen's size, and drawn once it lands: a backdrop's body never reads
    /// a file or decodes 2560 px, and the copy is blurred and dimmed, so the
    /// screen's size draws the same (issue 4582).
    func image(_ v: Int) -> UIImage? {
        guard v > 0 else { return nil }
        if let image = images.object(forKey: NSNumber(value: v)) { return image }
        read(v)
        return smallCopies[v]
    }

    /// The pictures the picks name.
    private var namedPictures: Set<Int> {
        Set([everywhere.picture.v] + bots.values.flatMap { $0.values.map(\.picture.v) }).subtracting([0])
    }

    /// Makes the small copies the picks still lack, each off the main actor
    /// and drawn as it lands, and lets go of those no pick names. One that
    /// can't be read now (the device not unlocked yet) is tried again after
    /// the next change or read.
    private func keepSmallCopies() {
        let named = namedPictures
        smallCopies = smallCopies.filter { named.contains($0.key) }
        for v in named where smallCopies[v] == nil && !makingSmallCopies.contains(v) && !unreadable.contains(v) {
            makingSmallCopies.insert(v)
            let url = pictureURL(v)
            let side = Self.smallSide
            Task.detached(priority: .userInitiated) { [weak self] in
                let image = Self.decode(url, longSide: side)
                let file = image?.jpegData(compressionQuality: 0.8)
                await MainActor.run {
                    guard let self else { return }
                    self.makingSmallCopies.remove(v)
                    // Only for the picks as they are now: one removed meanwhile stays gone, and one whose picture didn't decode has none.
                    guard let image, self.namedPictures.contains(v), !self.unreadable.contains(v) else { return }
                    self.smallCopies[v] = image
                    try? file?.write(to: self.smallURL(v), options: .atomic)
                    // Drawn now by a backdrop already waiting for its picture.
                    self.objectWillChange.send()
                }
            }
        }
    }

    /// Whether the copy can be drawn: in memory, or on disk and not found
    /// unreadable. A copy still being read counts, so the pick stays applied
    /// (its small copy drawn) until the picture lands.
    func pictureReadable(_ v: Int) -> Bool {
        guard v > 0, !unreadable.contains(v) else { return false }
        return images.object(forKey: NSNumber(value: v)) != nil || hasPicture(v)
    }

    /// Versions being read, and ones whose copy didn't decode.
    private var reading: Set<Int> = []
    private var unreadable: Set<Int> = []

    private func read(_ v: Int) {
        guard !reading.contains(v), !unreadable.contains(v) else { return }
        reading.insert(v)
        let url = pictureURL(v)
        let side = min(Self.longSide, Self.screenLongSide)
        Task.detached(priority: .userInitiated) { [weak self] in
            let image = Self.decode(url, longSide: side)
            await MainActor.run {
                guard let self else { return }
                self.reading.remove(v)
                if let image {
                    self.remember(image, v)
                    self.keepSmallCopies()
                } else {
                    self.unreadable.insert(v)
                    self.smallCopies[v] = nil
                }
                // Drawn now: the backdrops showing this pick read it again.
                self.objectWillChange.send()
            }
        }
    }

    /// The largest screen's longest side, in pixels; the stored size
    /// before a scene is up.
    private static var screenLongSide: CGFloat {
        let sides = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.nativeBounds }
            .map { max($0.width, $0.height) }
        return sides.max() ?? longSide
    }

    /// A stored copy, decoded no larger than `longSide` (ImageIO, so the
    /// whole copy never decodes).
    nonisolated static func decode(_ url: URL, longSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail)
    }

    /// Picks whose copy is gone (a restore without the folder) drop the picture: glow again if that was the kind.
    func dropMissingPictures() {
        if everywhere.picture.v > 0, !hasPicture(everywhere.picture.v) { saveEverywhere(everywhere.withoutPicture()) }
        var all = bots
        var changed = false
        for (dashboard, mine) in bots {
            for (profile, pick) in mine where pick.picture.v > 0 && !hasPicture(pick.picture.v) {
                // A bot whose whole pick was the picture shows the Everywhere one again, as a bot with none does.
                all[dashboard]?[profile] = pick.kind == .picture ? nil : pick.withoutPicture()
                if all[dashboard]?.isEmpty == true { all[dashboard] = nil }
                changed = true
            }
        }
        if changed {
            bots = all
            if all.isEmpty { defaults.removeObject(forKey: Self.botsKey) } else if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.botsKey) }
        }
        sweepPictures()
        keepSmallCopies()
    }

    /// Deletes copies no pick names (a removal that failed, a bot or dashboard
    /// removed while its copy couldn't go) once they're a minute old, so a
    /// pick still being saved is left alone.
    private func sweepPictures(now: Date = Date()) {
        guard picksRead else { return }
        let named = namedPictures
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".jpg") {
            guard let kind = ["picture-", "small-"].first(where: { name.hasPrefix($0) }),
                  let v = Int(name.dropFirst(kind.count).dropLast(".jpg".count)), v > 0, !named.contains(v) else { continue }
            let url = folder.appendingPathComponent(name)
            guard let made = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(made) > 60 else { continue }
            images.removeObject(forKey: NSNumber(value: v))
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The brightest and darkest areas of a picture, as "#RRGGBB": it's cut
    /// into a 12 by 12 grid and each cell averaged, so one speck doesn't
    /// stand for an area.
    static func areas(of image: UIImage) -> (bright: String, dark: String) {
        let side = 12
        guard let cg = image.cgImage,
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return ("#808080", "#808080") }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return ("#808080", "#808080") }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var bright: (CustomAccentColor.RGB, Double)?
        var dark: (CustomAccentColor.RGB, Double)?
        for cell in 0..<(side * side) {
            let color = CustomAccentColor.RGB(red: Double(bytes[cell * 4]) / 255, green: Double(bytes[cell * 4 + 1]) / 255, blue: Double(bytes[cell * 4 + 2]) / 255)
            let luminance = CustomAccentColor.luminance(color)
            if bright == nil || luminance > bright!.1 { bright = (color, luminance) }
            if dark == nil || luminance < dark!.1 { dark = (color, luminance) }
        }
        return (ConduitBackgroundReadability.hex(bright!.0), ConduitBackgroundReadability.hex(dark!.0))
    }
}

// MARK: Drawing

/// A pick as a screen's background: the solid, the gradient, or the picture
/// blurred with the screen's ground laid over it by Dim. Drawn only in a mode
/// where it's applied; elsewhere the caller keeps the glow.
struct ConduitBackgroundFill: View {
    let background: ConduitBackground
    let mode: ConduitBackground.Mode
    let image: UIImage?

    var body: some View {
        drawn
            // The picture is scaled to fill and then blurred, so it draws
            // past the frame it's given. Clipping only hides that, and the
            // spill still takes taps (as the backdrop's glows did). A fill
            // is never a control. ConduitBackdrop and the settings preview
            // already ignore taps; the fill does too, so dropping either of
            // those later can't uncover the spill. The preview sits in the
            // Window background card, and the spill covered that card.
            .allowsHitTesting(false)
    }

    @ViewBuilder private var drawn: some View {
        switch background.kind {
        case .solid:
            Color(rgb: ConduitBackgroundReadability.rgb(background.solidPick(mode).color))
        case .gradient:
            let pick = background.gradientPick(mode)
            LinearGradient(
                colors: [Color(rgb: ConduitBackgroundReadability.rgb(pick.from)), Color(rgb: ConduitBackgroundReadability.rgb(pick.to))],
                startPoint: Self.start(pick.angle),
                endPoint: Self.end(pick.angle)
            )
        case .picture:
            let ground = Color(rgb: ConduitBackgroundReadability.ground(mode))
            ZStack {
                ground
                if let image {
                    // In the frame we're given. A GeometryReader let a tall
                    // photo lay out at its own point size (a stored copy is
                    // up to 2560px on a scale of 1), which is what spilled
                    // out of the preview.
                    ground
                        .overlay {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                        .blur(radius: background.picture.blur, opaque: true)
                        .clipped()
                }
                ground.opacity(background.picture.dim / 100)
            }
        case .glow:
            Color.clear
        }
    }

    /// A CSS angle's start and end, as the desktop draws it: 0 runs bottom to top, 90 left to right.
    static func start(_ angle: Double) -> UnitPoint {
        let radians = angle * .pi / 180
        return UnitPoint(x: 0.5 - sin(radians) / 2, y: 0.5 + cos(radians) / 2)
    }

    static func end(_ angle: Double) -> UnitPoint {
        let radians = angle * .pi / 180
        return UnitPoint(x: 0.5 + sin(radians) / 2, y: 0.5 - cos(radians) / 2)
    }
}

extension Color {
    init(rgb: CustomAccentColor.RGB) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1)
    }
}
