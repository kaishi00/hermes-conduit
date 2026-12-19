import AppIntents
import SwiftUI
import WidgetKit

struct LivePageChoice: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Live Pages")
    static let defaultQuery = LivePageQuery()
    let id: String
    let title: String?

    var displayRepresentation: DisplayRepresentation {
        if let title { return DisplayRepresentation(title: "\(title)") }
        return DisplayRepresentation(title: "Open Conduit to refresh")
    }
}

struct LivePageQuery: EntityQuery {
    func suggestedEntities() async throws -> [LivePageChoice] {
        LivePagesWidgetSnapshot.read()?.pages.map { LivePageChoice(id: $0.id, title: $0.title) } ?? []
    }

    func entities(for identifiers: [String]) async throws -> [LivePageChoice] {
        let pages = LivePagesWidgetSnapshot.read()?.pages ?? []
        // Keep a missing pin's identity. Returning no choice would turn
        // that widget into a feed of unrelated pages.
        return identifiers.map { id in
            LivePageChoice(id: id, title: pages.first { $0.id == id }?.title)
        }
    }
}

enum LivePagesColor: String, AppEnum {
    case blue, green, purple, pink
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Color")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .blue: "Blue", .green: "Green", .purple: "Purple", .pink: "Pink"
    ]

    var tint: Color {
        switch self {
        case .blue: .blue
        case .green: .green
        case .purple: .purple
        case .pink: .pink
        }
    }
}

struct LivePagesConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Live Pages"

    @Parameter(title: "Pinned page") var page: LivePageChoice?
    @Parameter(title: "List", default: true) var list: Bool
    @Parameter(title: "Description", default: false) var showDescription: Bool
    @Parameter(title: "Version", default: true) var showVersion: Bool
    @Parameter(title: "Date", default: true) var showDate: Bool
    @Parameter(title: "Color", default: .blue) var color: LivePagesColor

    static var parameterSummary: some ParameterSummary {
        When(widgetFamily: .equalTo, .systemSmall) {
            Summary {
                \.$page
                \.$showDescription
                \.$showVersion
                \.$showDate
                \.$color
            }
        } otherwise: {
            Summary {
                \.$page
                \.$list
                \.$showDescription
                \.$showVersion
                \.$showDate
                \.$color
            }
        }
    }
}

struct LivePagesWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: ConduitWidgetKind.livePages, intent: LivePagesConfiguration.self,
                               provider: LivePagesProvider()) { entry in
            LivePagesView(entry: entry)
                .environment(\.locale, WidgetLocalization.locale(language: entry.language))
        }
        .configurationDisplayName("Live Pages")
        .description("Pin a Live Page or show the latest updates.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

private struct LivePagesEntry: TimelineEntry {
    let date = Date()
    let configuration: LivePagesConfiguration
    let language: String
    let pages: [LivePagesWidgetSnapshot.Page]
    let presentation: LivePagesWidgetPresentation
}

private struct LivePagesProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> LivePagesEntry {
        entry(for: LivePagesConfiguration(), in: context, read: .unavailable)
    }

    private func entry(for configuration: LivePagesConfiguration, in context: Context,
                       read: LivePagesWidgetSnapshot.ReadResult) -> LivePagesEntry {
        let language = WidgetSnapshotStore.production?.read()?.appLanguage ?? "system"
        let pin = configuration.page?.id
        let presentation = LivePagesWidgetPresentation(small: context.family == .systemSmall,
                                                       list: configuration.list, pin: pin)
        let count = presentation.showsList ? (context.family == .systemLarge ? 6 : 3) : 1
        let pages = read.snapshot?.selection(pin: pin, limit: count) ?? []
        return LivePagesEntry(configuration: configuration, language: language, pages: pages,
                              presentation: presentation)
    }

    func snapshot(for configuration: LivePagesConfiguration, in context: Context) async -> LivePagesEntry {
        entry(for: configuration, in: context, read: LivePagesWidgetSnapshot.readResult())
    }

    func timeline(for configuration: LivePagesConfiguration, in context: Context) async -> Timeline<LivePagesEntry> {
        let read = LivePagesWidgetSnapshot.readResult()
        let entry = entry(for: configuration, in: context, read: read)
        let policy = read.retryDate(from: entry.date).map(TimelineReloadPolicy.after) ?? .never
        return Timeline(entries: [entry], policy: policy)
    }
}

private struct LivePagesView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.dynamicTypeSize) private var size
    let entry: LivePagesEntry
    private var options: LivePagesConfiguration { entry.configuration }
    private var tint: Color { options.color.tint }
    private var limit: Int {
        let tall = size.isAccessibilitySize || options.showDescription
        return family == .systemLarge ? (tall ? 4 : 6) : (tall ? 2 : 3)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(WidgetLocalization.string("Live Pages", language: entry.language), systemImage: "doc.richtext")
                    .font(.caption.bold())
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            if let page = entry.pages.first {
                if !entry.presentation.showsList {
                    Spacer(minLength: 0)
                    row(page, featured: true)
                } else {
                    ForEach(entry.pages.prefix(limit)) { page in
                        if let url = LivePagesWidgetLink(page: page).url {
                            Link(destination: url) {
                                row(page, featured: false)
                                    .frame(maxHeight: .infinity)
                                    .contentShape(Rectangle())
                            }
                        } else {
                            row(page, featured: false)
                                .frame(maxHeight: .infinity)
                        }
                    }
                }
            } else {
                Spacer(minLength: 0)
                Text(verbatim: WidgetLocalization.string("Open Conduit to refresh", language: entry.language))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(15)
        .privacySensitive()
        .widgetURL(entry.presentation.destination(for: entry.pages).url)
        .containerBackground(for: .widget) {
            LinearGradient(colors: [tint.opacity(0.15), tint.opacity(0.02)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private func row(_ page: LivePagesWidgetSnapshot.Page, featured: Bool) -> some View {
        VStack(alignment: .leading, spacing: featured ? 5 : 1) {
            HStack(spacing: 6) {
                Text(verbatim: page.title)
                    .font(featured ? .headline : .subheadline.bold())
                    .lineLimit(featured ? 2 : 1)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if !featured { detail(page) }
            }
            if options.showDescription && !page.summary.isEmpty {
                Text(verbatim: page.summary)
                    .font(featured ? .subheadline : .caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(featured ? (family == .systemLarge ? 7 : 2) : 1)
            }
            if featured { detail(page) }
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ page: LivePagesWidgetSnapshot.Page) -> some View {
        HStack(spacing: 5) {
            if options.showVersion {
                Text(verbatim: "v\(page.version)").fontWeight(.semibold).foregroundStyle(tint)
            }
            if options.showDate, let updated = page.updated {
                Text(updated, style: .relative).foregroundStyle(.secondary)
            }
        }
        .font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
    }
}
