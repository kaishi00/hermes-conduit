//
//  BotsHomeList.swift
//  Conduit
//
//  Bots Home's list view and the small pieces option A of issue 3845 added
//  around the grid: the grid / list switch in the title bar, remembered on
//  this device; a row per bot with its face, whole name, last activity and
//  one line of what it's doing; Group Chats' "+ New" and the card that says
//  how to start a room. The grid stays the default on a phone; the Bots
//  list without Bots Home (the drawer shell) keeps its own rows.
//

import SwiftUI

/// How Bots Home draws its bots: portraits on a grid, or rows.
enum BotsHomeLayoutChoice: String, CaseIterable, Identifiable {
    case grid
    case list

    var id: String { rawValue }

    /// Where the choice is kept: this device only, as the Sessions bar's
    /// own look is (issue 3845: "The choice is remembered").
    static let storageKey = "botsHome.layout"

    /// A kept value this build doesn't know reads as the grid.
    static func stored(_ raw: String) -> BotsHomeLayoutChoice {
        BotsHomeLayoutChoice(rawValue: raw) ?? .grid
    }

    var title: String {
        switch self {
        case .grid: return AppLocalization.string("Grid")
        case .list: return AppLocalization.string("List")
        }
    }

    var systemImage: String {
        switch self {
        case .grid: return "square.grid.2x2.fill"
        case .list: return "list.bullet"
        }
    }
}

/// The grid / list switch beside search and + in Bots Home's title bar: two
/// glyphs in one glass capsule, the chosen one lit.
struct BotsHomeLayoutToggle: View {
    @Binding var choice: BotsHomeLayoutChoice
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(BotsHomeLayoutChoice.allCases) { option in
                Button {
                    guard choice != option else { return }
                    Haptics.selection()
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { choice = option }
                } label: {
                    Image(systemName: option.systemImage)
                        .font(.system(size: 14, weight: .semibold))
                        .conduitFixedGlyph()
                        .foregroundStyle(choice == option ? Color.conduitAccent : Color.secondary)
                        .frame(width: 38, height: 36)
                        .background(
                            Capsule().fill(Color.conduitAccent.opacity(choice == option ? 0.18 : 0))
                        )
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(option.title))
                .accessibilityAddTraits(choice == option ? .isSelected : [])
                .macTooltip(option.title)
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 44)
        .conduitGlassControl(cornerRadius: 22, interactive: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bots.layout")
    }
}

/// When a bot last talked, as a chat list says it: now, 14m, 3h, Yesterday,
/// a weekday within the week, else the date.
enum BotsHomeListTime {
    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                      locale: Locale = AppLocalization.formattingLocale) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return AppLocalization.string("now") }
        var calendar = calendar
        calendar.locale = locale
        if seconds < 12 * 3600 || calendar.isDate(date, inSameDayAs: now) {
            let formatter = DateComponentsFormatter()
            formatter.calendar = calendar
            formatter.unitsStyle = .abbreviated
            formatter.maximumUnitCount = 1
            formatter.allowedUnits = seconds < 3600 ? [.minute] : [.hour]
            return formatter.string(from: max(seconds, 60)) ?? ""
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return ChatListSection.yesterday.title
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if seconds < 6 * 86_400 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("Md")
        }
        return formatter.string(from: date)
    }

    /// Hermes' `last_active`, in seconds or milliseconds; nil when unset.
    static func date(lastActive: Double?) -> Date? {
        guard let lastActive, lastActive > 0 else { return nil }
        return Date(timeIntervalSince1970: lastActive > 10_000_000_000 ? lastActive / 1000 : lastActive)
    }
}

/// One bot on Bots Home's list (issue 3845): its face with its ring and
/// needs-you count, its whole name and when it last talked, then one line,
/// what it's doing now in its status color, else its Bot Chat's newest
/// message; a needs-you count at the end. A tap opens the Bot Chat (or puts
/// the bot in or out of a room being started); a touch and hold has the
/// same menu as its portrait.
struct BotsHomeListRow<Face: View, Menu: View>: View {
    let name: String
    let status: BotPortraitStatus
    /// Its last line when idle: the Bot Chat's newest message.
    let subtitle: String
    let lastActive: Date?
    let isPinned: Bool
    /// Its Bot Chat has a reply the user hasn't seen (issue 4349).
    var isUnread = false
    var room: BotPortraitRoom = .off
    var selection: V2RowSelection = .none
    /// Spoken after the name and status: a combined dashboard's name.
    var accessibilityExtra: String?
    var hint: String
    let onTap: () -> Void
    /// The face, at the row's size.
    @ViewBuilder let face: (CGFloat) -> Face
    @ViewBuilder let menu: () -> Menu
    @ScaledMetric(relativeTo: .body) private var faceSize: CGFloat = 44

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                face(faceSize)
                    .frame(width: faceSize + 8, height: faceSize + 8)
                    .overlay(alignment: .topTrailing) {
                        if case .needsYou(let count) = status {
                            BotNeedsYouBadge(count: count, size: 18)
                                .offset(x: 3, y: -3)
                        } else if isUnread {
                            BotsHomeUnreadDot(size: 12)
                                .offset(x: 1, y: -1)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if room == .member {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(.black)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.conduitAccent))
                                .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 2))
                                .offset(x: 3, y: 3)
                        }
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: name)
                            .scaledFont(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .scaledFont(.caption2.weight(.bold))
                                .foregroundStyle(Color.primary.opacity(0.35))
                                .accessibilityHidden(true)
                        }
                        Spacer(minLength: 4)
                        if let time {
                            Text(verbatim: time)
                                .scaledFont(.footnote)
                                .foregroundStyle(Color.primary.opacity(0.45))
                                .lineLimit(1)
                        }
                    }
                    HStack(alignment: .center, spacing: 6) {
                        statusLine
                        Spacer(minLength: 4)
                        if case .needsYou(let count) = status {
                            BotNeedsYouBadge(count: count, size: 20)
                        }
                    }
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { menu() }
        .rosterListRow(selection: selection)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityHint(Text(room.hint ?? hint))
        .v2SelectedTrait(selection)
    }

    private var time: String? { lastActive.map { BotsHomeListTime.label($0) } }

    /// What it's doing, with a dot (an orb while it works) in the status's
    /// color, else its last message.
    @ViewBuilder
    private var statusLine: some View {
        if status == .idle {
            Text(verbatim: subtitle)
                .scaledFont(.subheadline)
                .foregroundStyle(Color.primary.opacity(0.58))
                .lineLimit(1)
        } else {
            HStack(spacing: 5) {
                if let orb = status.orb {
                    ConduitOrb(state: orb, displaySize: 12, moving: false)
                } else if case .needsYou = status {
                    EmptyView()
                } else if case .waiting = status, let symbol = status.symbol {
                    // It goes on by itself: the grid pill's hourglass, not a dot.
                    Image(systemName: symbol)
                        .scaledFont(.caption2)
                        .foregroundStyle(status.tint)
                } else {
                    Circle()
                        .fill(status.tint)
                        .frame(width: 7, height: 7)
                }
                Text(verbatim: status.title)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(status.tint)
                    .lineLimit(1)
            }
        }
    }

    private var accessibilityValue: String {
        [
            isPinned ? AppLocalization.string("Pinned") : "",
            accessibilityExtra ?? "",
            room.valuePart ?? "",
            isUnread ? AppLocalization.string("Unread") : "",
            status == .idle ? subtitle : status.title,
            time ?? "",
        ].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// Group Chats' New Group Chat on Bots Home: a small "+ New" beside its
/// heading (issue 3845), its target 44 points tall.
struct BotsHomeNewGroupButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .scaledFont(.caption.weight(.bold))
                    .accessibilityHidden(true)
                Text(AppLocalization.string("New"))
                    .scaledFont(.footnote.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .conduitGlassControl(cornerRadius: 15, interactive: false)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(Text(AppLocalization.string("New Group Chat")))
        .macTooltip(AppLocalization.string("New Group Chat"))
    }
}

/// Group Chats with no rooms yet (issue 3845): two of the bots' faces
/// meeting over a +, and how to start a room, on a dashed card. The list
/// view's rows don't drag, so there it names the menu's Start a Room with….
struct BotsHomeRoomHintCard: View {
    /// The first two bots shown, whose faces meet.
    let bots: [BotProfile]
    var layout: BotsHomeLayoutChoice = .grid

    private var text: String {
        switch layout {
        case .grid: return AppLocalization.string("Hold one bot over another to start a room.", table: .bots)
        case .list: return AppLocalization.string("Touch and hold a bot and choose Start a Room with… to start a room.", table: .bots)
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            if bots.count == 2 {
                ZStack {
                    BotMonogramView(bot: bots[0], size: 30)
                        .offset(x: -13)
                    BotMonogramView(bot: bots[1], size: 30)
                        .offset(x: 13)
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.black)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.conduitAccent))
                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 64)
                .accessibilityHidden(true)
            }
            Text(verbatim: text)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
        .accessibilityElement(children: .combine)
    }
}
