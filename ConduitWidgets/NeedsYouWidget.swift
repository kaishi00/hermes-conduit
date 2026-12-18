import AppIntents
import SwiftUI
import WidgetKit

struct NeedsYouWidgetConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Needs you"

    @Parameter(title: "Show waiting counts", default: false)
    var showsCounts: Bool
}

struct NeedsYouWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: ConduitWidgetKind.needsYou,
            intent: NeedsYouWidgetConfiguration.self,
            provider: NeedsYouWidgetProvider()
        ) { entry in
            NeedsYouWidgetView(entry: entry)
                .environment(\.locale, WidgetLocalization.locale(language: entry.appLanguage))
        }
        .configurationDisplayName("Needs you")
        .description("Open Needs you in Conduit. Optionally show the last checked waiting counts.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct NeedsYouWidgetEntry: TimelineEntry {
    let date: Date
    let appLanguage: String
    let showsCounts: Bool
    let snapshot: NeedsYouWidgetSnapshot?
}

struct NeedsYouWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> NeedsYouWidgetEntry {
        NeedsYouWidgetEntry(date: Date(), appLanguage: "system", showsCounts: false, snapshot: nil)
    }

    func snapshot(for configuration: NeedsYouWidgetConfiguration, in context: Context) async -> NeedsYouWidgetEntry {
        let now = Date()
        // The launcher keeps the language even when waiting counts are off or expired.
        let language = WidgetSnapshotStore.production?.read()?.appLanguage ?? "system"
        let snapshot = configuration.showsCounts ? NeedsYouWidgetStore.production?.read(at: now) : nil
        return NeedsYouWidgetEntry(date: now, appLanguage: language, showsCounts: configuration.showsCounts, snapshot: snapshot)
    }

    func timeline(for configuration: NeedsYouWidgetConfiguration, in context: Context) async -> Timeline<NeedsYouWidgetEntry> {
        let entry = await snapshot(for: configuration, in: context)
        let refresh = entry.date.addingTimeInterval(NeedsYouWidgetSnapshot.lifetime)
        if let expires = entry.snapshot?.expiresAt {
            // Hide the last value even when WidgetKit delays its next read.
            let expired = NeedsYouWidgetEntry(date: expires, appLanguage: entry.appLanguage, showsCounts: true, snapshot: nil)
            return Timeline(entries: [entry, expired], policy: .after(expires))
        }
        return Timeline(entries: [entry], policy: .after(refresh))
    }
}

private struct NeedsYouWidgetView: View {
    let entry: NeedsYouWidgetEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.locale) private var locale

    private func string(_ key: String) -> String {
        WidgetLocalization.string(key, language: entry.appLanguage)
    }

    private func countText(_ value: Int) -> String {
        let limit = NeedsYouWidgetSnapshot.limit
        let number = min(value, limit).formatted(.number.locale(locale))
        return value >= limit ? number + "+" : number
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(string("Needs you"), systemImage: "bell.badge")
                .font(.headline)
                .lineLimit(2)
            Spacer(minLength: 0)
            if let snapshot = entry.snapshot {
                VStack(alignment: .leading, spacing: 5) {
                    if family == .systemMedium, !dynamicTypeSize.isAccessibilitySize {
                        HStack {
                            count(snapshot, snapshot.approvals, icon: "checkmark.shield", title: "Approval needed")
                            count(snapshot, snapshot.questions, icon: "questionmark.circle", title: "Question")
                            count(snapshot, snapshot.workstreams, icon: "list.bullet.rectangle", title: "Work (widget workstreams)")
                        }
                    } else {
                        Text(verbatim: countText(snapshot.total))
                            .font(.title.bold().monospacedDigit())
                            .accessibilityLabel(Text(verbatim: string("Waiting for you")))
                            .accessibilityValue(Text(verbatim: snapshot.accessibilityCount(language: entry.appLanguage, locale: locale)))
                    }
                    Text(snapshot.fetchedAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .privacySensitive()
            } else {
                Text(verbatim: string(entry.showsCounts ? "Open Conduit to refresh" : "Open Conduit"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.background, for: .widget)
        .widgetURL(NeedsYouWidgetSnapshot.openURL)
    }

    private func count(_ snapshot: NeedsYouWidgetSnapshot, _ value: Int, icon: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(countText(value), systemImage: icon)
                .font(.subheadline.bold().monospacedDigit())
            Text(verbatim: string(title))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: string(title)))
        .accessibilityValue(Text(verbatim: snapshot.accessibilityCount(value, language: entry.appLanguage, locale: locale)))
    }
}
