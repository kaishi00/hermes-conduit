import SwiftUI

/// An event a bot's rule brought to its Bot Chat (Edit Bot > Events): who
/// sent it, where, its headline and the sender's words. The words are
/// outside content, so they show as plain text, never as Markdown with its
/// links and pictures. A notice opens to its words; one that woke the bot
/// has the bot's reply right below, so folded it's one line naming what
/// started the turn, as a cron report the bot acts on is. A webhook event's
/// link (its issue or pull request) opens below the card, in the browser.
struct ConnectorEventCard: View {
    let event: ConnectorEvent
    let timestamp: String
    /// The row's key in `disclosure`, so a rebuilt row stays open.
    let disclosureID: String
    @Environment(\.chatRowDisclosure) private var disclosure
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapped: Bool?

    private var expanded: Bool {
        tapped ?? disclosure?.isExpanded(disclosureID, default: false) ?? false
    }

    private var oneLine: Bool { event.woke && !expanded }

    /// Whether folding hides anything: the words, or a turn's headline.
    private var expandable: Bool { !event.words.isEmpty || (event.woke && !event.headline.isEmpty) }

    private var footer: some View {
        HStack(spacing: 6) {
            Text(verbatim: event.byline.isEmpty ? event.source : event.byline)
                .lineLimit(1)
            if let time = MessageTimestampFormatter.displayString(for: timestamp) {
                Text(verbatim: "·")
                Text(time)
            }
        }
        .scaledFont(.caption2)
        .foregroundStyle(.tertiary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            card
            if let link = event.link {
                Link(destination: link) {
                    Label(AppLocalization.string("Open \(link.host ?? link.absoluteString)"),
                          systemImage: "arrow.up.right.square")
                        .scaledFont(.caption)
                        .lineLimit(1)
                }
                .padding(.leading, 16)
                .accessibilityIdentifier("connector.event.link")
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var card: some View {
        Button {
            Haptics.selection()
            let opens = !expanded
            disclosure?.willToggle(disclosureID, to: opens)
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { tapped = opens }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: ConnectorEventSource.symbol(event.source))
                        .scaledFont(.caption.weight(.bold))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: event.title)
                        .scaledFont(.caption.weight(.bold))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    if oneLine {
                        footer
                            .layoutPriority(-1)
                    }
                    Spacer(minLength: 4)
                    if expandable {
                        Text(expanded ? AppLocalization.string("Show less") : AppLocalization.string("Show all"))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .scaledFont(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                if !oneLine {
                    VStack(alignment: .leading, spacing: 6) {
                        if !event.headline.isEmpty {
                            Text(verbatim: event.headline)
                                .scaledFont(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !event.words.isEmpty {
                            Text(verbatim: event.words)
                                .scaledFont(.subheadline)
                                .foregroundStyle(Color.primary)
                                .lineLimit(expanded ? nil : 4)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        footer
                    }
                    .id(expanded)
                    .transition(.rowFoldSwap)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!expandable)
        .accessibilityValue(expandable ? (expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")) : "")
        .accessibilityHint(expandable ? (expanded ? AppLocalization.string("Shows less") : AppLocalization.string("Shows more")) : "")
        .accessibilityIdentifier("connector.event")
    }
}
