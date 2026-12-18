import SwiftUI
import WidgetKit

/// Inbox feeds on the Home Screen: how many reports wait unread and the
/// newest of them, from the feeds that aren't muted, as the Inbox's All
/// unread lists them. The widget reads them itself with the pass Conduit
/// keeps for it (InboxWidgetAccess), so a report shows without Conduit
/// running: a report's push and WidgetKit every so often reload it. A
/// report opens on its own page when tapped.
struct InboxWidget: Widget {
    let kind = ConduitWidgetKind.inbox

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: InboxWidgetTimelineProvider()) { entry in
            InboxWidgetView(entry: entry)
                // Dates drawn with a Text style (.relative, .time) follow the
                // language the widget's words are in, not the device's.
                .environment(\.locale, WidgetLocalization.locale(language: entry.snapshot?.appLanguage ?? "system"))
        }
        .configurationDisplayName("Inbox")
        .description("Your unread feed reports, newest first.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct InboxWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: InboxWidgetSnapshot?
}

struct InboxWidgetTimelineProvider: TimelineProvider {
    /// How often WidgetKit is asked to reload it, beside each report's push.
    static let refresh: TimeInterval = 30 * 60

    func placeholder(in context: Context) -> InboxWidgetEntry {
        InboxWidgetEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (InboxWidgetEntry) -> Void) {
        // Only while Conduit keeps the widget a pass for that dashboard.
        let access = InboxWidgetKeychain.load()
        let kept = InboxWidgetStore.production?.read()
        // A store renamed since shows its new name.
        let shown = access.flatMap { access in kept.flatMap { $0.showing(access) ? $0.relabeled(access) : nil } }
        completion(InboxWidgetEntry(date: Date(), snapshot: shown))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<InboxWidgetEntry>) -> Void) {
        Task {
            let snapshot = await Self.read()
            let now = Date()
            completion(Timeline(entries: [InboxWidgetEntry(date: now, snapshot: snapshot)],
                                policy: .after(now.addingTimeInterval(Self.refresh))))
        }
    }

    /// The unread reports of the stores the pass names (InboxWidgetFeed.read).
    static func read() async -> InboxWidgetSnapshot? {
        await InboxWidgetFeed.read(
            access: InboxWidgetKeychain.load(), store: InboxWidgetStore.production,
            language: WidgetSnapshotStore.production?.read()?.appLanguage ?? "system",
            currentAccess: InboxWidgetKeychain.load) { pass, path in
                try await LocationHostClient.requestJSON(pass: pass, path: path, method: "GET", body: nil, timeout: 20)
            }
    }
}

private struct InboxWidgetView: View {
    let entry: InboxWidgetEntry

    @Environment(\.widgetFamily) private var family
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var language: String { entry.snapshot?.appLanguage ?? "system" }

    private func string(_ key: String) -> String {
        WidgetLocalization.string(key, language: language)
    }

    /// The rows the size holds: one fewer at accessibility text sizes.
    private var rowCount: Int {
        let rows = family == .systemLarge ? InboxWidgetSnapshot.maximumReports : 3
        return dynamicTypeSize.isAccessibilitySize ? max(1, rows - 1) : rows
    }

    /// The count is formatted in the language the widget's words are in,
    /// as the Plan limits widget formats its shares.
    private var locale: Locale { WidgetLocalization.locale(language: language) }

    private var count: String {
        guard let snapshot = entry.snapshot else { return "" }
        return snapshot.more
            ? String(format: string("More than %@ unread"), locale: locale, snapshot.unread.formatted(.number.locale(locale)))
            : String(format: string("%lld unread"), locale: locale, snapshot.unread)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let snapshot = entry.snapshot {
                if snapshot.needsConduit {
                    Text(verbatim: string(PulseWidgetNote.openConduit))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                if snapshot.reports.isEmpty {
                    if !snapshot.needsConduit {
                        Text(verbatim: string("No unread reports"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if family == .systemSmall {
                    small(snapshot)
                } else {
                    ForEach(snapshot.reports.prefix(rowCount)) { report in
                        Link(destination: InboxWidgetLink(dashboardID: report.dashboardID ?? snapshot.dashboardID, report: report).url) {
                            row(report)
                        }
                    }
                }
            } else {
                Text(verbatim: string("Open Conduit to see your feeds."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(.background, for: .widget)
        // The small size opens its report; past their rows, the others
        // open Conduit.
        .widgetURL(family == .systemSmall ? entry.snapshot.flatMap { snapshot in
            snapshot.reports.first.map { InboxWidgetLink(dashboardID: $0.dashboardID ?? snapshot.dashboardID, report: $0).url }
        } : nil)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "tray.full")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(verbatim: string("Inbox"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .lineLimit(1)
            Spacer(minLength: 4)
            if family != .systemSmall, let snapshot = entry.snapshot, !snapshot.reports.isEmpty {
                Text(verbatim: count)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// The count, then the newest report.
    private func small(_ snapshot: InboxWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: count)
                .font(.headline)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let report = snapshot.reports.first {
                row(report, lines: 3)
            }
        }
    }

    /// A report: a mark when it's critical, its feed (and the store's name
    /// past the profile in use), its title, and how long ago it came.
    private func row(_ report: InboxWidgetReport, lines: Int = 1) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Circle()
                .fill(report.critical ? Color.red : Color.accentColor)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(verbatim: report.source.map { "\(report.feedName) · \($0)" } ?? report.feedName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(report.critical ? Color.red : Color.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(report.at, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                Text(verbatim: report.title)
                    .font(.caption)
                    .lineLimit(lines)
            }
        }
        .privacySensitive()
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: report.critical ? string("Critical") : ""))
    }
}
