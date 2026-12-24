//
//  CardExport.swift
//  Conduit
//
//  A card taken out of Conduit (docs/FEATURE_MAP.md: Cards Hermes shows):
//  its words and its tables and charts as the host writes them (`POST
//  /boards/export`, so desktop gives out the same), and its picture as this
//  phone draws it. Always the card on screen, with what the user set on it.
//  Conduit for desktop's: desktop src/renderer/src/state/cardExport.ts.
//

import SwiftUI
import UIKit

/// What the host gives out of a card.
struct CardExport {
    struct Table: Equatable {
        let title: String?
        let csv: String
    }

    let markdown: String
    let tables: [Table]

    init?(_ answer: [String: Any]) {
        guard let markdown = answer["markdown"] as? String, let tables = answer["tables"] as? [[String: Any]] else { return nil }
        self.markdown = markdown
        self.tables = tables.compactMap { table in
            (table["csv"] as? String).map { Table(title: table["title"] as? String, csv: $0) }
        }
    }

    /// The card's tables and charts by name, in the order the host gives
    /// them out; nil for one with none.
    static func data(in card: [String: Any]) -> [String?] {
        let elements = (card["sections"] as? [[String: Any]] ?? []).flatMap { $0["items"] as? [[String: Any]] ?? [] }
        let own: [String?] = card["table"] != nil || card["chart"] != nil ? [card["title"] as? String] : []
        return own + elements.filter { ["table", "chart"].contains($0["kind"] as? String ?? "") }.map { $0["label"] as? String }
    }

    /// The card with what the user put in its fields as the fields' values.
    static func card(_ card: [String: Any], values: [String: String]) -> [String: Any] {
        changingItems(of: card) { item in
            guard item["kind"] as? String == "field", let id = item["id"] as? String, let value = values[id] else { return item }
            return item.merging(["value": value]) { _, new in new }
        }
    }

    /// The card as its picture shows it: at rest, with no code to run. The
    /// buttons among its parts stay, for the picture to leave out, so each
    /// part keeps its place.
    static func still(_ card: [String: Any]) -> [String: Any] {
        var still = card
        for key in ["code", "state", "actions", "frames"] { still[key] = nil }
        return still
    }

    private static func changingItems(of card: [String: Any], _ change: ([String: Any]) -> [String: Any]) -> [String: Any] {
        guard let sections = card["sections"] as? [[String: Any]] else { return card }
        var card = card
        card["sections"] = sections.map { section in
            guard let items = section["items"] as? [[String: Any]] else { return section }
            return section.merging(["items": items.map(change)]) { _, new in new }
        }
        return card
    }

    /// A file's name from a card's title, which may hold anything.
    static func filename(_ title: String?, _ pathExtension: String) -> String {
        let words = (title ?? "").components(separatedBy: CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters).union(.newlines))
            .joined(separator: " ").split(separator: " ").joined(separator: " ")
        let name = words.prefix(80).trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? "Card" : name) + "." + pathExtension
    }
}

/// Where a card's words and tables are written: its host, while its plugin
/// has "card-export".
struct CardExportAccess {
    static let capability = "card-export"

    let export: @MainActor (_ card: [String: Any]) async throws -> CardExport

    static func path(profile: String) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile)]
        return "/api/plugins/conduit_push/boards/export?" + (components.percentEncodedQuery ?? "")
    }

    /// By the way a card's pages go: to the chat's own dashboard.
    static func through(_ client: PagesClient) -> CardExportAccess {
        CardExportAccess { card in
            guard let export = CardExport(try await client.request(path(profile: client.profile), "POST", ["card": card])) else {
                throw PagesClient.Failure.malformed
            }
            return export
        }
    }
}

/// The card a RichComposedCard draws now, for the menu under it.
@MainActor
final class DrawnCard {
    /// The one drawing it: what's set here holds that view, so it's let go as the view goes.
    private(set) weak var owner: AnyObject?
    /// Its JSON, with the fields' values as they stand.
    private(set) var json: (@MainActor () -> [String: Any])?
    /// Kept by the card and its parts as they're drawn: the earlier frame its
    /// picture is scrubbed to, if any, each section's tab and each table's sort.
    var frame: RichCardImageSource?
    var tabs: [Int: Int] = [:]
    var sorts: [[Int]: RichTableSort] = [:]

    func draw(_ owner: AnyObject, json: @escaping @MainActor () -> [String: Any]) {
        self.owner = owner
        self.json = json
    }

    /// Another view may have taken over before this one's gone.
    func letGo(_ owner: AnyObject) {
        guard self.owner === owner else { return }
        json = nil
    }

    var look: CardLook { CardLook(tabs: tabs, sorts: sorts, frame: frame) }
}

/// What the user picked on a card that its JSON doesn't say.
struct CardLook {
    /// The tab picked in a section, by the section's place.
    var tabs: [Int: Int] = [:]
    /// A table's sort, by its section's place and its own.
    var sorts: [[Int]: RichTableSort] = [:]
    var frame: RichCardImageSource?
}

extension EnvironmentValues {
    /// Set over a card that can be exported.
    @Entry var drawnCard: DrawnCard?
    /// Set over a card being drawn for its picture, as the one on screen
    /// looks: a table is shown whole, and nothing is there to tap.
    @Entry var cardPicture: CardLook?
    /// Set in the exported picture: its images report here while they load.
    @Entry var pictureLoads: PictureLoads?
}

/// Export under a card: its picture, its words, and each of its tables and
/// charts as a CSV file.
struct ExportCardMenu: View {
    let title: String?
    let drawn: DrawnCard
    /// Nil where the plugin can't write the words and the tables.
    let access: CardExportAccess?

    @Environment(\.self) private var environment
    @State private var isBusy = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Menu {
                // Read as the menu opens, when the card may have changed.
                let names = CardExport.data(in: drawn.json?() ?? [:])
                Button { run(sharePicture) } label: {
                    Label(AppLocalization.string("Share Image…", table: .chat), systemImage: "photo")
                }
                if let access {
                    Button { run { try await copyText(access) } } label: {
                        Label(AppLocalization.string("Copy Text", table: .chat), systemImage: "doc.on.doc")
                    }
                    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                        Button { run { try await shareTable(index, access) } } label: {
                            Label(names.count > 1
                                  ? AppLocalization.string("Share “\(name ?? String(index + 1))” as CSV…", table: .chat)
                                  : AppLocalization.string("Share as CSV…", table: .chat), systemImage: "tablecells")
                        }
                    }
                }
            } label: {
                Text(AppLocalization.string("Export", table: .chat))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(isBusy)
            .accessibilityIdentifier("cards.export")
            if failed {
                Text(AppLocalization.string("Couldn’t export the card. Try again.", table: .chat))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        isBusy = true
        failed = false
        Task { @MainActor in
            defer { isBusy = false }
            do { try await work() } catch { failed = true }
        }
    }

    private func sharePicture() async throws {
        guard let json = drawn.json?(), let png = await CardPicture.png(of: json, as: drawn.look, in: environment) else { throw PagesClient.Failure.malformed }
        try await share(png, named: CardExport.filename(title, "png"))
    }

    private func copyText(_ access: CardExportAccess) async throws {
        guard let json = drawn.json?() else { throw PagesClient.Failure.malformed }
        UIPasteboard.general.string = try await access.export(json).markdown
        Haptics.success()
    }

    private func shareTable(_ index: Int, _ access: CardExportAccess) async throws {
        guard let json = drawn.json?() else { throw PagesClient.Failure.malformed }
        let tables = try await access.export(json).tables
        guard tables.indices.contains(index) else { throw PagesClient.Failure.malformed }
        try await share(Data(tables[index].csv.utf8), named: CardExport.filename(tables[index].title ?? title, "csv"))
    }

    private func share(_ data: Data, named filename: String) async throws {
        // The presenter first: its first use clears the staging folder.
        let presenter = MediaPreviewPresenter.shared
        let staged = await Task.detached(priority: .userInitiated) {
            MediaPreviewPresenter.stage(data: data, filename: filename)
        }.value
        guard let staged, presenter.presentShare(stagedFile: staged.file, in: staged.directory) else {
            throw PagesClient.Failure.malformed
        }
    }
}

/// The images a card's picture still waits for.
@MainActor
final class PictureLoads {
    private(set) var waiting = 0

    func begin() { waiting += 1 }
    func end() { waiting -= 1 }

    /// False when they're still loading at the limit.
    func finish(within limit: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while waiting > 0 {
            guard clock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

/// A card drawn again whole, however much of it is on screen, in a window
/// nobody sees.
@MainActor
enum CardPicture {
    private static let width: CGFloat = 480
    private static let scale: CGFloat = 2
    /// A card too long or too large for these many pixels is drawn smaller, whole.
    private static let maxSide: CGFloat = 16_000
    private static let maxPixels: CGFloat = 32_000_000
    /// Past this many square points there's no picture: the window it's drawn
    /// in is held at the screen's own scale, whatever the picture's is.
    private static let maxArea: CGFloat = 12_800_000
    private static let settles: Duration = .milliseconds(600)
    /// The card's images mostly come from the cache they were shown from; one
    /// that left it loads again, and past this there's no picture.
    private static let imagesLimit: Duration = .seconds(15)

    /// How large a card of this size is drawn; nil for one too large to draw.
    static func fittingScale(_ size: CGSize) -> CGFloat? {
        let area = size.width * size.height
        guard size.width >= 1, size.height >= 1, max(size.width, size.height) <= maxSide, area <= maxArea else { return nil }
        return min(scale, maxSide / max(size.width, size.height), (maxPixels / area).squareRoot())
    }

    static func png(of json: [String: Any], as look: CardLook = CardLook(), in environment: EnvironmentValues) async -> Data? {
        guard let card = RichCard(normalized: CardExport.still(json), id: 0),
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return nil }
        let loads = PictureLoads()
        let host = UIHostingController(rootView: AnyView(
            RichComposedCard(card: card)
                .padding(16)
                .background(Color(uiColor: .systemBackground))
                .environment(\.richCardActions, nil)
                .environment(\.drawnCard, nil)
                .environment(\.cardPicture, look)
                .environment(\.pictureLoads, loads)
                // Outermost, so what's set above stands.
                .environment(\.self, environment)))
        host.safeAreaRegions = []
        let ideal = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        // A table wider than the card widens the picture.
        let wide = max(width, ideal.width.rounded(.up))
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal - 1
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        window.overrideUserInterfaceStyle = environment.colorScheme == .dark ? .dark : .light
        window.rootViewController = host
        // As tall as the card from the start, so a grid makes its lower images too and they're waited for.
        window.frame = CGRect(x: 0, y: 0, width: wide, height: min(max(100, ideal.height.rounded(.up)), maxSide, maxArea / wide))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try? await Task.sleep(for: settles)
        guard await loads.finish(within: imagesLimit) else { return nil }
        let tall = host.sizeThatFits(in: CGSize(width: wide, height: .greatestFiniteMagnitude)).height.rounded(.up)
        let size = CGSize(width: wide, height: tall)
        guard let fits = fittingScale(size) else { return nil }
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = fits
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
    }
}
