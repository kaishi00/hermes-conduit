import SwiftUI
import UIKit
import WidgetKit

/// Your bots on the Home Screen, each with its face, one tap from its Bot
/// Chat (issue 3666): one widget for every bot, rather than a launcher
/// widget for each.
struct BotsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ConduitWidgetKind.bots, provider: BotsTimelineProvider()) { entry in
            BotsWidgetView(entry: entry)
        }
        .configurationDisplayName("Bots")
        .description("Your bots, each one tap from its Bot Chat.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct BotsWidgetEntry: TimelineEntry {
    let date: Date
    let bots: [WidgetBot]
    let appLanguage: String

    static func make(snapshot: WidgetSnapshot?) -> Self {
        Self(date: Date(), bots: WidgetBots.bots(in: snapshot), appLanguage: snapshot?.appLanguage ?? "system")
    }
}

struct BotsTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> BotsWidgetEntry { .make(snapshot: nil) }

    func getSnapshot(in context: Context, completion: @escaping (BotsWidgetEntry) -> Void) {
        completion(.make(snapshot: WidgetSnapshotStore.production?.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BotsWidgetEntry>) -> Void) {
        // The app reloads every widget when it publishes a new snapshot.
        completion(Timeline(entries: [.make(snapshot: WidgetSnapshotStore.production?.read())], policy: .never))
    }
}

private struct BotsWidgetView: View {
    let entry: BotsWidgetEntry

    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Four across; two rows in the medium size, four in the large, one
    /// fewer at accessibility text sizes so the names still fit.
    private var rows: Int {
        let rows = family == .systemLarge ? 4 : 2
        return dynamicTypeSize.isAccessibilitySize ? rows - 1 : rows
    }

    private var faceSize: CGFloat { family == .systemLarge ? 52 : 40 }

    var body: some View {
        Group {
            if entry.bots.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.2")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: WidgetLocalization.string("Open Conduit to see your bots.", language: entry.appLanguage))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let shown = Array(entry.bots.prefix(rows * 4))
                Grid(horizontalSpacing: 8, verticalSpacing: family == .systemLarge ? 14 : 8) {
                    ForEach(0..<Int((Double(shown.count) / 4).rounded(.up)), id: \.self) { row in
                        GridRow {
                            ForEach(0..<4, id: \.self) { column in
                                let index = row * 4 + column
                                if index < shown.count {
                                    botLink(shown[index])
                                } else {
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .containerBackground(.background, for: .widget)
    }

    @ViewBuilder
    private func botLink(_ bot: WidgetBot) -> some View {
        let tile = VStack(spacing: 4) {
            face(bot)
            Text(verbatim: bot.name)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .privacySensitive()
        }
        .frame(maxWidth: .infinity)
        if let link = bot.link {
            Link(destination: link) { tile }
                .accessibilityLabel(Text(verbatim: bot.name))
                .accessibilityValue(Text(verbatim: bot.isPinned ? WidgetLocalization.string("Pinned", language: entry.appLanguage) : ""))
        } else {
            tile
        }
    }

    @ViewBuilder
    private func face(_ bot: WidgetBot) -> some View {
        Group {
            if let data = NotificationAvatars.picture(profile: bot.profile, dashboardID: bot.workspace.dashboardID.uuidString),
               let image = UIImage(data: data) {
                // A tinted or clear Home Screen keeps the face's detail
                // rather than filling it with the tint, as the launchers'
                // artwork does.
                if #available(iOS 18.0, *), renderingMode == .accented {
                    Image(uiImage: image)
                        .resizable()
                        .widgetAccentedRenderingMode(.accentedDesaturated)
                        .scaledToFill()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            } else {
                ZStack {
                    Circle().fill(.quaternary)
                    Text(verbatim: bot.initial)
                        .font(.system(size: faceSize * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: faceSize, height: faceSize)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
