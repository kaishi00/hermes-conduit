//
//  ReasoningEffortSteps.swift
//  Conduit
//
//  The model sheet's reasoning control: a row of named steps, Off to Ultra,
//  the level picked in the accent colour and named with its place above the
//  row (layout B of desktop issue 1158, Eric 2026-12-05, replacing the
//  rising bars of 2026-11-08). A tap picks a step. A finger slides along the
//  row and the level follows the step it's over, with a selection tick each
//  time it crosses into another; the level is sent once, when the finger
//  lifts. A drag that starts up or down scrolls the sheet.
//

import SwiftUI

struct ReasoningEffortSteps: View {
    /// The runtime's effort word ("none" when off).
    let effort: String
    let disabled: Bool
    /// The levels offered, lowest first: a setting Hermes takes fewer
    /// levels for (a helper's slot has no Ultra) shows only those, as does
    /// a model that takes fewer. An `effort` that isn't among them is named
    /// above the row with no step lit.
    var levels: [ReasoningEffortLevel] = ReasoningEffortLevel.allCases
    /// What an empty `effort` means where it isn't Off: a setting that
    /// follows another one's reasoning ("Same as chats"). No step is lit.
    var unsetTitle: String? = nil
    /// The level the finger lifted on, or VoiceOver stepped to.
    let onCommit: (ReasoningEffortLevel) -> Void

    /// The level under the finger while it slides.
    @State private var dragLevel: ReasoningEffortLevel?
    /// This drag started up or down: it's the sheet's scroll, not a slide.
    @State private var dragIsScroll = false
    @ScaledMetric(relativeTo: .footnote) private var rowHeight: CGFloat = 34

    /// The level whose step holds `x` across a row `width` wide: each level
    /// owns an equal step, and a finger past either end stays on the end
    /// level.
    static func level(atX x: CGFloat, width: CGFloat, levels: [ReasoningEffortLevel] = ReasoningEffortLevel.allCases) -> ReasoningEffortLevel {
        guard width > 0 else { return levels[0] }
        let index = Int((x / width * CGFloat(levels.count)).rounded(.down))
        return levels[min(max(index, 0), levels.count - 1)]
    }

    /// The level VoiceOver's swipe up or down lands on. One not set, or that
    /// Conduit doesn't list, steps from Medium. From a level the model doesn't
    /// take it's the nearest offered on that side, or nowhere (nil) with none
    /// there.
    static func level(stepping current: ReasoningEffortLevel?, by step: Int, levels: [ReasoningEffortLevel] = ReasoningEffortLevel.allCases) -> ReasoningEffortLevel? {
        let from = current ?? .medium
        let index: Int
        if let offered = levels.firstIndex(of: from) {
            index = offered + step
        } else {
            // It sits between the offered ones under it and over it.
            let lower = ReasoningEffortLevel.allCases.prefix { $0 != from }
            index = levels.filter(lower.contains).count + (step > 0 ? 0 : -1)
            guard levels.indices.contains(index) else { return nil }
        }
        return levels[min(max(index, 0), levels.count - 1)]
    }

    /// The effort follows another setting's: nothing of its own is lit.
    private var isUnset: Bool {
        unsetTitle != nil && effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var shownLevel: ReasoningEffortLevel? {
        dragLevel ?? (isUnset ? nil : ReasoningEffortLevel(runtimeEffort: effort))
    }

    /// The level and its place ("High · step 5 of 8"), what an unset
    /// setting follows, or a gateway word Conduit doesn't list.
    private var shownTitle: String {
        if let level = shownLevel, let index = levels.firstIndex(of: level) {
            return AppLocalization.string("\(level.title) · step \(String(index + 1)) of \(String(levels.count))", table: .settings)
        }
        if isUnset, let unsetTitle { return unsetTitle }
        return ReasoningEffortLevel.displayTitle(for: effort)
    }

    /// What VoiceOver reads: the level's name alone.
    private var spokenTitle: String {
        if let shownLevel { return shownLevel.title }
        if isUnset, let unsetTitle { return unsetTitle }
        return ReasoningEffortLevel.displayTitle(for: effort)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(AppLocalization.string("Reasoning"))
                Spacer(minLength: 8)
                Text(verbatim: shownTitle)
                    .contentTransition(.numericText())
            }
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(levels) { level in
                        step(level)
                    }
                }
                .padding(3)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .contentShape(Rectangle())
                // A tap picks its step at once.
                .onTapGesture(coordinateSpace: .local) { location in
                    guard !disabled else { return }
                    Haptics.selection()
                    onCommit(Self.level(atX: location.x, width: proxy.size.width, levels: levels))
                }
                // A slide, alongside the sheet's scroll: a drag that starts
                // up or down is left to the scroll and picks nothing.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .local)
                        .onChanged { value in
                            guard !disabled else { return }
                            if dragLevel == nil, !dragIsScroll,
                               abs(value.translation.height) > abs(value.translation.width) {
                                dragIsScroll = true
                            }
                            guard !dragIsScroll else { return }
                            let level = Self.level(atX: value.location.x, width: proxy.size.width, levels: levels)
                            guard level != dragLevel else { return }
                            dragLevel = level
                            Haptics.selection()
                        }
                        .onEnded { value in
                            let slid = !dragIsScroll && dragLevel != nil
                            dragIsScroll = false
                            dragLevel = nil
                            guard slid, !disabled else { return }
                            onCommit(Self.level(atX: value.location.x, width: proxy.size.width, levels: levels))
                        }
                )
            }
            .frame(height: rowHeight)
            .animation(ConduitMotion.response, value: shownLevel)
        }
        .opacity(disabled && dragLevel == nil ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(AppLocalization.string("Reasoning")))
        .accessibilityValue(Text(verbatim: spokenTitle))
        .accessibilityAdjustableAction { direction in
            guard !disabled else { return }
            let step: Int
            switch direction {
            case .increment: step = 1
            case .decrement: step = -1
            @unknown default: return
            }
            guard let level = Self.level(stepping: shownLevel, by: step, levels: levels) else { return }
            Haptics.selection()
            onCommit(level)
        }
        .accessibilityIdentifier("modelPicker.reasoningSteps")
    }

    private func step(_ level: ReasoningEffortLevel) -> some View {
        let on = level == shownLevel
        return Text(verbatim: level.shortTitle)
            .scaledFont(on ? .footnote.weight(.semibold) : .footnote)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(on ? Color.black.opacity(0.85) : Color.primary.opacity(0.75))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if on {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.conduitAccent)
                }
            }
    }
}
