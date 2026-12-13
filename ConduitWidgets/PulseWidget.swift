import AppIntents
import SwiftUI
import WidgetKit

/// Pulse on the Home Screen (issue 2190): the newest open cards, each with
/// Done, Do it and Not now working in place, read from the host by the
/// widget itself (PulseWidgetAccess). A tap on a card's words opens it on
/// the Pulse screen.
struct PulseWidget: Widget {
    let kind = ConduitWidgetKind.pulse

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PulseWidgetProvider()) { entry in
            PulseWidgetView(entry: entry)
                // Dates drawn with a Text style (.relative, .time) follow the
                // language the widget's words are in, not the device's.
                .environment(\.locale, WidgetLocalization.locale(language: entry.snapshot?.appLanguage ?? "system"))
        }
        .configurationDisplayName("Pulse")
        .description("See what Pulse brought up, and handle it without opening Conduit.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct PulseWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: PulseWidgetSnapshot?
}

struct PulseWidgetProvider: TimelineProvider {
    /// How often WidgetKit is asked to reload it; every Pulse push does too.
    static let refresh: TimeInterval = 45 * 60

    func placeholder(in context: Context) -> PulseWidgetEntry {
        PulseWidgetEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (PulseWidgetEntry) -> Void) {
        // Only while Conduit keeps the widget a pass for that dashboard.
        let access = PulseWidgetKeychain.load()
        let kept = PulseWidgetStore.production?.read()
        completion(PulseWidgetEntry(date: Date(), snapshot: kept?.dashboardID == access?.dashboardID ? kept : nil))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PulseWidgetEntry>) -> Void) {
        Task {
            let snapshot = await Self.read()
            let next = Date().addingTimeInterval(Self.refresh)
            completion(Timeline(entries: [PulseWidgetEntry(date: Date(), snapshot: snapshot)], policy: .after(next)))
        }
    }

    /// Pulse's feed, read with the pass Conduit keeps for the widget, kept
    /// as the last good read; that read when the host can't be reached, and
    /// nothing when Conduit hasn't given the widget a pass (no Pulse on the
    /// dashboard in use, or Conduit not opened since the widget was added).
    /// A pass refused as signed out after Conduit saved a renewed one for
    /// the same dashboard reads once more with it, as the Plan limits
    /// widget does (issue 2902), so the two widgets agree.
    static func read(store: PulseWidgetStore? = PulseWidgetStore.production,
                     access: PulseWidgetAccess? = PulseWidgetKeychain.load(),
                     currentAccess: () -> PulseWidgetAccess? = PulseWidgetKeychain.load,
                     retried: Bool = false) async -> PulseWidgetSnapshot? {
        guard let access else {
            // Conduit took the pass away: nothing of it stays on disk, even
            // a read that finished just as it went.
            store?.remove()
            return nil
        }
        // The last good read for this dashboard, read again after each
        // request: Do it, Done or Not now may have written meanwhile.
        var previous: PulseWidgetSnapshot? {
            let kept = store?.read()
            return kept?.dashboardID == access.dashboardID ? kept : nil
        }
        let language = WidgetSnapshotStore.production?.read()?.appLanguage ?? "system"
        do {
            let feed = try await LocationHostClient.requestJSON(
                pass: access.pass, path: PulseWidgetFeed.feedPath(looks: access.serves(PulseWidgetAccess.looksCapability)),
                method: "GET", body: nil, timeout: 12)
            guard var snapshot = PulseWidgetFeed.snapshot(from: feed, access: access, appLanguage: language, heading: {
                WidgetLocalization.string(PulseWidgetFeed.headingKey(kind: $0, topic: $1), language: language)
            }) else { return previous }
            // An empty list says when Pulse looks next (Settings > Pulse's Next look).
            if snapshot.cards.isEmpty, snapshot.quietUntil == nil,
               let state = try? await LocationHostClient.requestJSON(pass: access.pass, path: PulseWidgetFeed.base,
                                                                     method: "GET", body: nil, timeout: 8),
               (state["daily_report"] as? Bool) == true,
               let next = (state["next_report_at"] as? NSNumber)?.doubleValue {
                snapshot = snapshot.with(nextLookAt: .some(Date(timeIntervalSince1970: next)))
            }
            // Conduit took the pass away or changed dashboards meanwhile:
            // this answer is no longer the widget's to show.
            guard currentAccess()?.dashboardID == access.dashboardID else { return nil }
            // It reached the host: a note that it couldn't is answered.
            // Merged with what's saved at the moment it's written, so a
            // Do it's sent mark written during the request stays (issue 2213).
            guard let store else { return snapshot.merging(previous) }
            let fresh = snapshot
            var merged: PulseWidgetSnapshot?
            store.update { kept in
                // Asked again once coordinated: a switch while it waited
                // for another writer leaves the new dashboard's file alone.
                guard currentAccess()?.dashboardID == access.dashboardID else { return nil }
                merged = fresh.merging(kept?.dashboardID == access.dashboardID ? kept : nil)
                return merged
            }
            return merged
        } catch LocationHostError.signInRequired {
            if let current = currentAccess(), current.dashboardID == access.dashboardID,
               current.pass.headers != access.pass.headers {
                // A token that rotated while the read was out isn't a
                // reason to ask for Conduit: once more with the new pass.
                guard !retried else { return previous }
                return await read(store: store, access: current, currentAccess: currentAccess, retried: true)
            }
            let note = WidgetLocalization.string(PulseWidgetNote.openConduit, language: language)
            return previous?.with(note: .some(note), answeredByRead: true)
        } catch {
            return previous
        }
    }
}

private struct PulseWidgetView: View {
    let entry: PulseWidgetEntry

    @Environment(\.widgetFamily) private var family

    private var language: String { entry.snapshot?.appLanguage ?? "system" }

    private func string(_ key: String) -> String {
        WidgetLocalization.string(key, language: language)
    }

    /// The rows that fit: the top card on a small widget, two on a medium
    /// one, four on a large one.
    private var shownCount: Int {
        switch family {
        case .systemSmall: 1
        case .systemMedium: 2
        default: 4
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemLarge ? 10 : 6) {
            header
            if let snapshot = entry.snapshot {
                // Pulse's turns keep failing: said over the cards, in the
                // plugin's words, as the Pulse screen says it.
                if let trouble = snapshot.trouble {
                    Label {
                        Text(verbatim: trouble)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(family == .systemLarge ? 4 : 2)
                }
                if let note = snapshot.note {
                    Text(verbatim: note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                if snapshot.cards.isEmpty {
                    empty(snapshot)
                } else {
                    let shown = Array(snapshot.cards.prefix(shownCount))
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, card in
                        if index > 0 { Divider() }
                        if family == .systemSmall {
                            smallCard(card, snapshot: snapshot)
                        } else {
                            row(card, snapshot: snapshot)
                        }
                    }
                    let more = snapshot.openCount - shown.count
                    // A small widget's card and buttons take its whole face.
                    if more > 0, family != .systemSmall {
                        Text(verbatim: String(format: string("%lld more waiting"), locale: WidgetLocalization.locale(language: language), more))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(verbatim: string(PulseWidgetNote.openConduit))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(.background, for: .widget)
        // Anywhere outside a card's words and buttons opens the Pulse screen;
        // a small widget, which takes no links, opens at its card from
        // anywhere outside its buttons.
        .widgetURL(entry.snapshot.map {
            PulseWidgetLink(dashboardID: $0.dashboardID, card: family == .systemSmall ? $0.cards.first?.id : nil).url
        })
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(verbatim: string("Pulse"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
            Spacer(minLength: 0)
        }
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func empty(_ snapshot: PulseWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: string("Nothing open in Pulse"))
                .font(.subheadline.weight(.semibold))
            if snapshot.quietUntil != nil {
                Text(verbatim: string("Pulse is quiet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if snapshot.trouble == nil, let next = snapshot.nextLookAt, next > entry.date {
                HStack(spacing: 4) {
                    Text(verbatim: string("Next look"))
                    Text(next, style: .time)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    /// The words, which open the card on the Pulse screen on medium/large
    /// widgets where `Link(destination:)` is supported.
    private func words(_ card: PulseWidgetCard, snapshot: PulseWidgetSnapshot, headlineLines: Int,
                       sentenceLines: Int) -> some View {
        Link(destination: PulseWidgetLink(dashboardID: snapshot.dashboardID, card: card.id).url) {
            wordsContent(card, headlineLines: headlineLines, sentenceLines: sentenceLines)
        }
        .accessibilityElement(children: .combine)
    }

    private func wordsContent(_ card: PulseWidgetCard, headlineLines: Int, sentenceLines: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: card.heading)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .lineLimit(1)
            Text(verbatim: card.headline)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(headlineLines)
            if sentenceLines > 0, !card.sentence.isEmpty {
                Text(verbatim: card.sentence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(sentenceLines)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .privacySensitive()
    }

    /// The top card with Not now and Done under it, so a small widget does
    /// something where nothing can open Conduit: Apple HomeView shows only
    /// small widgets, sends their button taps to the iPhone and can't open
    /// an iPhone app (issue 2561). Do it stays on medium and large: a small
    /// widget can't tell it's on a screen the whole household sees.
    /// Small widgets use `.widgetURL` on the root rather than `Link`.
    private func smallCard(_ card: PulseWidgetCard, snapshot: PulseWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            wordsContent(card, headlineLines: 3, sentenceLines: 0)
                .accessibilityElement(children: .combine)
            buttons(card, snapshot: snapshot, offersDoIt: false)
                .layoutPriority(1)
        }
        .invalidatableContent()
    }

    private func row(_ card: PulseWidgetCard, snapshot: PulseWidgetSnapshot) -> some View {
        let large = family == .systemLarge
        return HStack(alignment: .center, spacing: 8) {
            words(card, snapshot: snapshot, headlineLines: large ? 2 : 1, sentenceLines: large ? 2 : 1)
            buttons(card, snapshot: snapshot)
        }
        .invalidatableContent()
    }

    private func buttons(_ card: PulseWidgetCard, snapshot: PulseWidgetSnapshot, offersDoIt: Bool = true) -> some View {
        HStack(spacing: 6) {
            if card.sentAt != nil {
                Image(systemName: "paperplane.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: string("Sent to Hermes.")))
            } else if offersDoIt, card.offersDoIt {
                Button(intent: PulseWidgetDoItIntent(card: card.id, dashboardID: snapshot.dashboardID)) {
                    icon("arrow.right.circle.fill", label: string("Do it"), prominent: true)
                }
                .buttonStyle(.plain)
            }
            if card.offersLater {
                Button(intent: PulseWidgetLaterIntent(card: card.id, dashboardID: snapshot.dashboardID)) {
                    icon("clock", label: string("Not now"), prominent: false)
                }
                .buttonStyle(.plain)
            }
            if card.offersDone {
                Button(intent: PulseWidgetDoneIntent(card: card.id, dashboardID: snapshot.dashboardID)) {
                    icon("checkmark.circle", label: string("Done"), prominent: false)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func icon(_ symbol: String, label: String, prominent: Bool) -> some View {
        Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(prominent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
            .accessibilityLabel(Text(verbatim: label))
    }
}
