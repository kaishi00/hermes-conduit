//
//  RichComposedCardViews.swift
//  Conduit
//
//  How a card Hermes built looks (RichComposedCard.swift), and the button
//  row any card can carry. Conduit owns the fonts, colors and spacing; a
//  section marked "more" folds until the card is opened. Fields keep what
//  the user types until a tap button sends it with the card.
//

import SwiftUI
import UIKit

struct RichComposedCard: View {
    let card: RichCard
    /// The markup of a card its reply may still be writing (ReplyCards): as
    /// it grows, what the user did to it stays. Nil for any other card.
    var growing: String? = nil
    /// Its whole block, once that's written; nil while it may still grow.
    var whole: String? = nil
    /// Its state values a tool's answer gives (ReplyCard.filled).
    var filled: [String] = []

    @State private var values: [String: String] = [:]
    /// A card with state or code runs it (CardProgram): what it draws shows,
    /// each field move reaches it, and its run buttons work.
    @StateObject private var program = CardProgram()
    @State private var open = false
    @State private var selectedFrameID: String?
    /// What this row keeps of a growing card.
    @State private var grown: GrowingCard?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.richCardActions) private var context
    @Environment(\.drawnCard) private var drawnCard
    @Environment(\.cardPicture) private var picture

    private var scrubbedFrameSource: RichCardImageSource? {
        if let picture { return picture.frame }
        guard card.frames.count > 1, selectedFrameID != nil else { return nil }
        let idx = RichCardFrameScrubber.resolvedIndex(for: selectedFrameID, in: card.frames)
        guard card.frames.indices.contains(idx), idx < card.frames.count - 1 else { return nil }
        return card.frames[idx].source
    }

    /// The first gateway image, by its section's and its own place.
    private var firstLocalImageLocation: (section: Int, element: Int)? {
        for section in card.sections {
            for element in section.elements {
                if element.kind == .image, case .gateway = element.imageSource {
                    return (section.place, element.place)
                }
            }
        }
        return nil
    }

    /// The card as its code draws it now, or as it came.
    private var shown: RichCard { card.runsCode ? program.drawn ?? card : card }

    /// A run button tapped, at its place in the card ("actions.0",
    /// "sections.0.items.1"): the card's code takes it. Nil until the code
    /// drew the card, and once it stopped, so run buttons are off.
    private var run: ((_ path: String) -> Void)? {
        guard card.runsCode, program.running else { return nil }
        let program = program
        return { program.run(path: $0) }
    }

    /// Each field's place in the card ("sections.0.items.1"), by its id.
    private var fieldPaths: [String: String] {
        var paths: [String: String] = [:]
        for section in card.sections {
            for element in section.elements {
                if let field = element.field, paths[field.id] == nil {
                    paths[field.id] = "sections.\(section.place).items.\(element.place)"
                }
            }
        }
        return paths
    }

    /// The fields' values as the user moves them: each change also goes to
    /// the card's code, which answers the card as it should now show.
    private var fieldValues: Binding<[String: String]> {
        Binding(get: { values }, set: { new in
            let old = values
            values = new
            // A growing card with no code yet may still get some, which then
            // hears what was typed before it.
            guard card.runsCode ? program.takesChanges : grown != nil else { return }
            let paths = fieldPaths
            let fields = card.sections.flatMap(\.elements).compactMap(\.field)
            for (id, value) in new where old[id] != value {
                guard let path = paths[id] else { continue }
                // A number as the schema writes it (a comma read as the point);
                // one still being typed stays here until it is a number.
                if let field = fields.first(where: { $0.id == id }), field.input == .number {
                    guard let number = field.numberText(value) else {
                        if card.runsCode {
                            program.hold(fieldID: id)
                        } else {
                            grown?.unanswered[id] = nil
                            grown?.held.insert(id)
                        }
                        continue
                    }
                    change(path, id, number)
                } else {
                    change(path, id, value)
                }
            }
        })
    }

    private func change(_ path: String, _ id: String, _ value: String) {
        guard !card.runsCode else { return program.change(path: path, fieldID: id, value: value) }
        grown?.held.remove(id)
        grown?.unanswered[id] = (path, value, CardProgram.nextChange())
    }

    var body: some View {
        // Frames are the card's own history: they come with the card, not its code.
        let shown = shown
        let firstLocal = firstLocalImageLocation
        RichInfoCardFrame(title: shown.title, source: shown.source) {
            VStack(alignment: .leading, spacing: 12) {
                // Keyed by place, so a tab picked stays with its section as others fold or open.
                ForEach(shownNodes(RichSection.tree(shown.sections)), id: \.section.place) { node in
                    RichComposedNode(card: shown, node: node, open: open,
                                     firstLocalImage: firstLocal.map { [$0.section, $0.element] },
                                     scrubbedFrameSource: scrubbedFrameSource, values: fieldValues, run: run)
                }
                if card.frames.count > 1 {
                    RichCardFrameScrubber(frames: card.frames, selectedFrameID: $selectedFrameID)
                }
                if picture == nil, shown.sections.contains(where: \.more) {
                    Button {
                        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { open.toggle() }
                    } label: {
                        Text(open ? AppLocalization.string("Show less") : AppLocalization.string("Show more"))
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
                if !shown.actions.isEmpty {
                    RichCardButtonRow(card: shown, buttons: shown.actions, values: values,
                                      run: run.map { run in { run("actions.\(shown.actions[$0].place)") } })
                }
                if card.runsCode, program.stopped {
                    Text(AppLocalization.string("This card's code stopped, so it shows as it came.", table: .chat))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { start() }
        // Its own: a live card's frames change with nothing else on it changing.
        .onChange(of: scrubbedFrameSource, initial: true) { _, new in drawnCard?.frame = new }
        .onDisappear {
            program.end()
            drawnCard?.letGo(program)
            grown?.leftAt = Date()
        }
        // One change for both: a tool's answer can give a value the card
        // already started with.
        .onChange(of: [card.normalizedJSON] + filled) { _, _ in
            if growing == nil { restart() } else { start() }
        }
        .onChange(of: whole) { _, new in grown?.whole = new }
        // What the code drew shows in each field the user isn't moving now.
        .onChange(of: program.answers) { _, _ in
            guard card.runsCode, let drawn = program.drawn else { return }
            for section in drawn.sections {
                for element in section.elements {
                    guard let field = element.field, !program.isPending(field.id) else { continue }
                    let value = field.startingValue
                    if values[field.id] != value { values[field.id] = value }
                }
            }
        }
        // A row kept for another chat (a branch keeps the same rows) starts
        // on that chat's own values: one chat's typing never goes with
        // another's tap. The same chat under its durable id keeps them.
        .onChange(of: context?.chat) { old, new in
            if let old, let new, context?.sameChat(old, new) == true {
                if !values.isEmpty || open {
                    RichCardFieldMemory.shared.keep(card: card, chat: new, values: values, open: open,
                                                    sameChat: sameChat)
                }
                return
            }
            restart()
        }
        // The plugin starting to keep card state starts the code again, on it.
        .onChange(of: context?.cardState != nil) { _, _ in startCode() }
        // A board's tabs draw one card at a time, so a tab switch remounts
        // this view: what was typed and folded is kept for when it's back.
        .onChange(of: values) { old, new in
            grown?.values = new
            // Seeding a card's starting values on mount isn't typing: only
            // a change to a filled card counts, so scrolling past cards
            // doesn't push out the one typed in.
            guard !old.isEmpty else { return }
            RichCardFieldMemory.shared.keep(card: card, chat: chat, values: new, open: open, sameChat: sameChat)
        }
        .onChange(of: open) { _, new in
            grown?.open = new
            RichCardFieldMemory.shared.keep(card: card, chat: chat, values: values, open: new, sameChat: sameChat)
        }
    }

    /// Outside a chat (the saved copy, a room, the call screen) nothing
    /// typed is kept.
    private var chat: String? { context?.chat }

    /// The open chat's test for one chat under two ids (AppState).
    private var sameChat: @MainActor (String, String) -> Bool { context?.sameChat ?? { $0 == $1 } }

    private func shownNodes(_ nodes: [RichSectionNode]) -> [RichSectionNode] {
        open ? nodes : nodes.filter { !$0.section.more }
    }

    /// The card as it stands on screen: what its code drew, the fields as the
    /// user left them, and the parts Show more opened.
    private func onScreen() -> [String: Any] {
        let json = (try? JSONSerialization.jsonObject(with: Data(shown.normalizedJSON.utf8))) as? [String: Any] ?? [:]
        var card = CardExport.card(json, values: values)
        if open, let sections = card["sections"] as? [[String: Any]] {
            card["sections"] = sections.map { $0.filter { $0.key != "more" } }
        }
        return card
    }

    private func restart() {
        values = [:]
        open = false
        grown = nil
        start()
    }

    private func start() {
        drawnCard?.draw(program, json: onScreen)
        let before = grow()
        startValues()
        startCode(from: before)
    }

    /// Takes up what the user did to the card this one grew from, here or
    /// in the row it takes the place of; nil when it grew from none.
    private func grow() -> GrowingCard? {
        guard let growing else { return nil }
        let before = GrowingCards.before(growing, whole: whole, chat: chat, sameChat: sameChat)
        if let before, values.isEmpty {
            values = before.values
            open = before.open
        }
        let now = GrowingCard(markup: growing, chat: chat, owner: program)
        now.values = values
        now.open = open
        now.whole = whole
        // Its code, once it has some, takes these over as it starts.
        if let before, !card.runsCode { now.takeOver(before) }
        GrowingCards.add(now)
        grown = now
        return before
    }

    /// Runs the card's code, saving its state on the chat's host.
    private func startCode(from before: GrowingCard? = nil) {
        // A live card that lost its code stops what ran for it.
        guard card.runsCode else { return program.end() }
        program.start(card, access: context?.cardState, growing: grown, from: before, filled: filled)
    }

    private func startValues() {
        if let kept = RichCardFieldMemory.shared.kept(card: card, chat: chat, sameChat: sameChat) {
            values = kept.values
            open = kept.open
        }
        for section in card.sections {
            for element in section.elements {
                if let field = element.field, values[field.id] == nil { values[field.id] = field.startingValue }
            }
        }
    }
}

/// A section with the sections inside it, laid out as it asks: a grid's in
/// its columns, a tabs section's one at a time under their labels (or
/// their numbers), as on desktop.
private struct RichComposedNode: View {
    let card: RichCard
    let node: RichSectionNode
    let open: Bool
    /// The first gateway image's section and element places.
    let firstLocalImage: [Int]?
    let scrubbedFrameSource: RichCardImageSource?
    @Binding var values: [String: String]
    let run: ((_ path: String) -> Void)?
    @State private var tab = 0
    @Environment(\.drawnCard) private var drawnCard
    @Environment(\.cardPicture) private var picture

    var body: some View {
        let section = node.section
        let inside = open ? node.inside : node.inside.filter { !$0.section.more }
        let override = firstLocalImage?.first == section.place ? firstLocalImage?.last : nil
        VStack(alignment: .leading, spacing: 12) {
            if !section.elements.isEmpty {
                RichComposedSection(card: card, section: section, overrideImageIndex: override,
                                    overrideImageSource: override != nil ? scrubbedFrameSource : nil,
                                    values: $values, run: run)
            }
            if !inside.isEmpty {
                switch section.layout {
                case .tabs:
                    let at = min(picture?.tabs[section.place] ?? tab, inside.count - 1)
                    // The picker shows the tab drawn, even once Show less folds the one picked.
                    Picker(selection: Binding(get: { at }, set: { tab = $0 })) {
                        ForEach(inside.indices, id: \.self) { index in
                            Text(verbatim: inside[index].section.label ?? String(index + 1)).tag(index)
                        }
                    } label: {
                        Text(verbatim: section.label ?? card.title ?? "")
                    }
                    .pickerStyle(.segmented)
                    child(inside[at])
                case .grid:
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading),
                                             count: section.columns), alignment: .leading, spacing: 12) {
                        ForEach(inside, id: \.section.place) { node in child(node) }
                    }
                case .row:
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(inside, id: \.section.place) { node in child(node) }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(inside, id: \.section.place) { node in child(node) }
                        }
                    }
                case .column:
                    ForEach(inside, id: \.section.place) { node in child(node) }
                }
            }
        }
        // For the card's picture, which starts from no pick of its own.
        .onChange(of: tab, initial: true) { _, new in drawnCard?.tabs[section.place] = new }
    }

    /// A section inside this one (type-erased: the view holds itself).
    private func child(_ node: RichSectionNode) -> AnyView {
        // By its place, so a tab's own picked tab isn't another tab's.
        AnyView(RichComposedNode(card: card, node: node, open: open, firstLocalImage: firstLocalImage,
                                 scrubbedFrameSource: scrubbedFrameSource, values: $values, run: run)
            .id(node.section.place))
    }
}

private struct RichComposedSection: View {
    let card: RichCard
    let section: RichSection
    var overrideImageIndex: Int? = nil
    var overrideImageSource: RichCardImageSource? = nil
    @Binding var values: [String: String]
    var run: ((_ path: String) -> Void)? = nil
    @Environment(\.cardPicture) private var picture

    var body: some View {
        let shown = section.elements.filter { $0.kind != .button }
        let buttonElements = section.elements.filter { $0.kind == .button && $0.button != nil }
        let buttons = buttonElements.compactMap(\.button)
        let place = section.place
        VStack(alignment: .leading, spacing: 8) {
            if !shown.isEmpty {
                if section.layout == .grid {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading),
                                             count: section.columns), alignment: .leading, spacing: 8) {
                        elements(shown)
                    }
                } else if section.row {
                    ViewThatFits(in: .horizontal) {
                        // The row measures its elements' own widths (text on one line,
                        // fields, pictures and bars at fixed widths), never the card's,
                        // so a row too wide for the card stacks instead
                        // (see EqualWidthHStack on children that defeat ViewThatFits).
                        HStack(alignment: .firstTextBaseline, spacing: 12) { elements(shown, inRow: true) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) { elements(shown) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) { elements(shown) }
                }
            }
            if !buttons.isEmpty, picture == nil {
                RichCardButtonRow(card: card, buttons: buttons, values: values,
                                  run: run.map { run in { run("sections.\(place).items.\(buttonElements[$0].place)") } })
            }
        }
    }

    @ViewBuilder
    private func elements(_ elements: [RichElement], inRow: Bool = false) -> some View {
        ForEach(elements, id: \.place) { element in
            RichElementView(
                element: element,
                spot: [section.place, element.place],
                inRow: inRow,
                liveSlot: card.live.map { "\($0)#s\(section.place)e\(element.place)" },
                overrideImageSource: element.place == overrideImageIndex ? overrideImageSource : nil,
                values: $values
            )
        }
    }
}

private struct RichElementView: View {
    let element: RichElement
    /// Its section's place and its own.
    let spot: [Int]
    /// Side by side in a row: takes its own width rather than the card's.
    var inRow = false
    /// Live card slot for smooth in-place frame swaps on composed images.
    var liveSlot: String? = nil
    /// Optional historical frame source when the user scrubs a live composed card.
    var overrideImageSource: RichCardImageSource? = nil
    @Binding var values: [String: String]

    var body: some View {
        switch element.kind {
        case .text:
            Text(verbatim: element.text ?? "")
                .scaledFont(font)
                .foregroundStyle(element.tone == .neutral && element.role == .caption ? Color.secondary : tint)
                .textSelection(.enabled)
                .frame(maxWidth: inRow ? nil : .infinity, alignment: .leading)
                .accessibilityAddTraits(element.role == .heading ? .isHeader : [])
        case .metric:
            VStack(alignment: .leading, spacing: 2) {
                if let label = element.label {
                    Text(verbatim: label).scaledFont(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: element.value ?? "")
                    .scaledFont(.title2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                if let change = element.change {
                    Text(verbatim: change).scaledFont(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        case .badge:
            Text(verbatim: element.text ?? "")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(element.tone == .neutral ? Color.secondary : tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill((element.tone == .neutral ? Color.secondary : tint).opacity(0.14)))
        case .icon:
            Image(systemName: element.symbol ?? "circle")
                .scaledFont(.title3)
                .foregroundStyle(element.tone == .neutral ? Color.secondary : tint)
                .accessibilityHidden(true)
        case .image:
            if let source = overrideImageSource ?? element.imageSource {
                // Historical frame scrubs must not overwrite the live card's
                // previous-frame continuity cache.
                RichCardImage(source: source, liveSlot: overrideImageSource == nil ? liveSlot : nil) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFit()
                    } else {
                        Color.secondary.opacity(0.1).frame(height: 120)
                    }
                }
                .frame(width: inRow ? 120 : nil)
                .frame(maxHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel(Text(verbatim: element.label ?? ""))
                .accessibilityHidden(element.label?.isEmpty ?? true)
            }
        case .progress:
            VStack(alignment: .leading, spacing: 4) {
                if let label = element.label {
                    Text(verbatim: label).scaledFont(.caption).foregroundStyle(.secondary)
                }
                ProgressView(value: min(max(element.progress ?? 0, 0), 1))
                    .tint(element.tone == .neutral ? Color.conduitAccent : tint)
            }
            .frame(width: inRow ? 120 : nil)
        case .divider:
            Divider()
        case .chart, .table:
            VStack(alignment: .leading, spacing: 6) {
                if let label = element.label {
                    Text(verbatim: label).scaledFont(.caption).foregroundStyle(.secondary)
                }
                if let chart = element.chart {
                    RichChartView(chart: chart)
                } else if let table = element.table {
                    RichTableView(table: table, spot: spot)
                }
            }
            .frame(width: inRow ? 240 : nil)
        case .field:
            if let field = element.field {
                RichFieldView(field: field, inRow: inRow, value: Binding(
                    get: { values[field.id] ?? field.startingValue },
                    set: { values[field.id] = $0 }))
            }
        case .button:
            EmptyView()
        }
    }

    private var font: ScaledFont {
        switch element.role {
        case .heading: return .headline
        case .body: return .subheadline
        case .caption: return .caption
        case .mono: return .system(.caption, design: .monospaced)
        }
    }

    private var tint: Color { RichToneColor.color(element.tone) }
}

enum RichToneColor {
    static func color(_ tone: RichTone) -> Color {
        switch tone {
        case .neutral: return Color.primary
        case .accent: return Color.conduitAccent
        case .good: return Color.green
        case .warning: return Color.orange
        case .bad: return Color.red
        }
    }
}

private struct RichFieldView: View {
    let field: RichField
    var inRow = false
    @Binding var value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label = field.label, field.input != .toggle {
                Text(verbatim: label).scaledFont(.caption).foregroundStyle(.secondary)
            }
            control
        }
        .frame(width: inRow ? 160 : nil, alignment: .leading)
        .frame(maxWidth: inRow ? nil : .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var control: some View {
        switch field.input {
        case .text:
            TextField(text: $value, prompt: field.placeholder.map { Text(verbatim: $0) }, axis: .vertical) {
                Text(verbatim: field.label ?? field.id)
            }
            .lineLimit(field.lines...max(field.lines, 8))
            .scaledFont(.subheadline)
            .textFieldStyle(.roundedBorder)
            // The host keeps this much of a field, so the card holds no more
            // than reaches Hermes.
            .onChange(of: value) { _, new in
                // Counted as the host counts it, in Unicode scalars.
                if new.unicodeScalars.count > RichField.maxTextCharacters {
                    value = String(String.UnicodeScalarView(new.unicodeScalars.prefix(RichField.maxTextCharacters)))
                }
            }
        case .number:
            VStack(alignment: .leading, spacing: 2) {
                TextField(text: $value, prompt: field.placeholder.map { Text(verbatim: $0) }) {
                    Text(verbatim: field.label ?? field.id)
                }
                // The decimal pad has no minus sign, so a field that takes one gets the keys that do.
                .keyboardType((field.min ?? -1) < 0 ? .numbersAndPunctuation : .decimalPad)
                .scaledFont(.subheadline)
                .textFieldStyle(.roundedBorder)
                // The host takes only a number in range, so a tap waits for one (RichCardButtonRow).
                if field.numberText(value) == nil {
                    Label {
                        Text(verbatim: field.numberRange)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill")
                    }
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                }
            }
        case .choice:
            Picker(selection: $value) {
                if !field.options.contains(value) {
                    Text(verbatim: "\u{2013}").tag(value)
                }
                ForEach(field.options, id: \.self) { option in
                    Text(verbatim: option).tag(option)
                }
            } label: {
                Text(verbatim: field.label ?? field.id)
            }
            .pickerStyle(.menu)
        case .toggle:
            Toggle(isOn: Binding(get: { value == "on" }, set: { value = $0 ? "on" : "off" })) {
                Text(verbatim: field.label ?? field.id).scaledFont(.subheadline)
            }
        case .slider:
            let number = field.number(value)
            let range = field.sliderRange(number)
            let shown = min(range.upperBound, max(range.lowerBound, number))
            HStack(spacing: 12) {
                Slider(value: Binding(get: { shown }, set: { value = RichField.written(field.rounded($0)) }),
                       in: range, step: field.step) {
                    Text(verbatim: field.label ?? field.id)
                }
                Text(verbatim: RichField.written(shown))
                    .scaledFont(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        case .stepper:
            let number = field.number(value)
            let less = field.stepped(number, up: false)
            let more = field.stepped(number, up: true)
            // Each end is checked after rounding, so a step never goes past min or max.
            Stepper {
                Text(verbatim: RichField.written(number)).scaledFont(.subheadline).monospacedDigit()
            } onIncrement: {
                if field.max.map({ more <= $0 }) ?? true { value = RichField.written(more) }
            } onDecrement: {
                if field.min.map({ less >= $0 }) ?? true { value = RichField.written(less) }
            }
            .accessibilityLabel(Text(verbatim: field.label ?? field.id))
            .accessibilityValue(Text(verbatim: RichField.written(number)))
        case .segmented:
            Picker(selection: $value) {
                // None picked yet shows as none, as a choice does.
                if !field.options.contains(value) {
                    Text(verbatim: "\u{2013}").tag(value)
                }
                ForEach(field.options, id: \.self) { option in
                    Text(verbatim: option).tag(option)
                }
            } label: {
                Text(verbatim: field.label ?? field.id)
            }
            .pickerStyle(.segmented)
        case .date where RichFieldDates.date(value) == nil:
            // No day yet: the picker would show today while a tap sent none,
            // so the day is picked first.
            Button {
                value = RichFieldDates.text(.now, timed: false)
            } label: {
                Label { Text("Not set") } icon: { Image(systemName: "calendar") }
                    .scaledFont(.subheadline)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(Text(verbatim: field.label ?? field.id))
            .accessibilityValue(Text("Not set"))
        case .date:
            let timed = value.contains("T")
            HStack(spacing: 8) {
                DatePicker(selection: Binding(
                    get: { RichFieldDates.date(value) ?? .now },
                    set: { value = RichFieldDates.text($0, timed: timed) }),
                           displayedComponents: timed ? [.date, .hourAndMinute] : [.date]) {
                    Text(verbatim: field.label ?? field.id)
                }
                .labelsHidden()
                .accessibilityLabel(Text(verbatim: field.label ?? field.id))
                // A field Hermes left without a day can go back to none.
                if field.value == nil {
                    Button {
                        value = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear"))
                }
            }
        }
    }
}

/// A date field's text, as the schema writes it: YYYY-MM-DD, or with THH:MM.
enum RichFieldDates {
    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter
    }

    private static let day = formatter("yyyy-MM-dd")
    private static let minute = formatter("yyyy-MM-dd'T'HH:mm")

    static func date(_ text: String) -> Date? {
        text.contains("T") ? minute.date(from: text) : day.date(from: text)
    }

    static func text(_ date: Date, timed: Bool) -> String {
        (timed ? minute : day).string(from: date)
    }
}

// MARK: - Buttons

/// Redraws what waits on an empty composer (a card's buttons, a board's
/// follow-ups) as the composer empties or fills, not on each keystroke or
/// guess the composer publishes (issue 2150).
struct RichDraftGate<Content: View>: View {
    @ObservedObject private var emptiness: ComposerEmptiness
    private let content: (Bool) -> Content

    init(composer: PredictiveStore, @ViewBuilder content: @escaping (Bool) -> Content) {
        _emptiness = ObservedObject(wrappedValue: composer.emptiness)
        self.content = content
    }

    var body: some View {
        content(emptiness.isEmpty)
    }
}

/// A card's buttons: open and copy work anywhere; send and tap only where
/// the open chat can send (RichCardActionContext), and only while it can.
struct RichCardButtonRow: View {
    let card: RichCard
    let buttons: [RichButton]
    let values: [String: String]
    /// A run button tapped, by its place in `buttons`: the card's code
    /// takes it. Nil where no code runs, so run buttons are off.
    var run: ((_ index: Int) -> Void)? = nil

    @Environment(\.richCardActions) private var context
    @Environment(\.openURL) private var openURL
    @ObservedObject private var taps = RichCardTapMemory.shared
    @State private var asking: RichButton?
    /// The chat the confirmation was asked in: answered in another (a switch
    /// beside the iPad's popover), it goes nowhere.
    @State private var askedChat: String?

    var body: some View {
        let shown = buttons.indices.filter { isShown(buttons[$0]) }
        if !shown.isEmpty {
            Group {
                if let composer = context?.composer {
                    RichDraftGate(composer: composer) { empty in rows(shown, draftEmpty: empty) }
                } else {
                    rows(shown, draftEmpty: true)
                }
            }
            .confirmationDialog(Text(verbatim: asking?.confirm ?? asking?.label ?? ""),
                                isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                                titleVisibility: .visible, presenting: asking) { button in
                Button(role: button.style == .destructive ? .destructive : nil) {
                    // A run button stays on the device: no chat to check.
                    if button.action == .run { return perform(button) }
                    // The same chat under its durable id is still where it was asked.
                    guard let context, let askedChat, context.sameChat(askedChat, context.chat) else {
                        Haptics.error()
                        return
                    }
                    perform(button)
                } label: {
                    Text(verbatim: button.label)
                }
            }
        }
    }

    private func isShown(_ button: RichButton) -> Bool {
        switch button.action {
        case .open: return button.openURL != nil
        case .copy: return true
        case .send: return context?.sends == true
        case .tap: return context?.tap != nil
        case .run: return true
        }
    }

    private func rows(_ shown: [Int], draftEmpty: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            // Ideal widths, so long labels stack rather than truncate side by side.
            HStack(spacing: 8) { row(shown, draftEmpty: draftEmpty, lines: 1) }
                .fixedSize(horizontal: true, vertical: false)
            // Stacked, a long label wraps instead of being cut.
            VStack(alignment: .leading, spacing: 8) { row(shown, draftEmpty: draftEmpty, lines: nil) }
        }
    }

    @ViewBuilder
    private func row(_ shown: [Int], draftEmpty: Bool, lines: Int?) -> some View {
        ForEach(shown, id: \.self) { index in
            let button = buttons[index]
            let state = button.id.flatMap { id in
                context.flatMap { taps.state(card: card, button: id, chat: $0.chat, sameChat: $0.sameChat) }
            }
            Button {
                Haptics.light()
                if button.confirm != nil || button.style == .destructive && button.action == .tap {
                    askedChat = context?.chat
                    asking = button
                } else if button.action == .run {
                    run?(index)
                } else {
                    perform(button)
                }
            } label: {
                HStack(spacing: 6) {
                    if state == .sending {
                        ProgressView().controlSize(.small)
                    } else if state == .sent {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                    } else if let symbol = button.symbol {
                        Image(systemName: symbol).accessibilityHidden(true)
                    }
                    if state == .sent {
                        Text("Sent")
                    } else {
                        Text(verbatim: button.label)
                    }
                }
                .scaledFont(.subheadline.weight(.semibold))
                .lineLimit(lines)
                .fixedSize(horizontal: false, vertical: lines == nil)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .foregroundStyle(foreground(button))
                .background(Capsule().fill(background(button)))
                // "Sent" alone wouldn't say which of the card's buttons went.
                .accessibilityLabel(state == .sent ? Text(verbatim: "\(button.label), ") + Text("Sent")
                                                   : Text(verbatim: button.label))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled(button, state: state, draftEmpty: draftEmpty))
        }
    }

    private func isDisabled(_ button: RichButton, state: RichCardTapMemory.State?, draftEmpty: Bool) -> Bool {
        switch button.action {
        case .open, .copy: return false
        // Code that stopped, or none running here, leaves it off.
        case .run: return run == nil
        case .send: return !draftEmpty || !(context?.canSend ?? false)
        // A tap sends the fields as shown, so it waits while a number is out of range.
        case .tap: return state != nil || !draftEmpty || !(context?.canSend ?? false) || !numbersFit
        }
    }

    private var numbersFit: Bool {
        card.sections.allSatisfy { section in
            section.elements.allSatisfy { element in
                guard let field = element.field, field.input == .number else { return true }
                return field.numberText(values[field.id] ?? field.startingValue) != nil
            }
        }
    }

    private func foreground(_ button: RichButton) -> Color {
        switch button.style {
        case .primary: return .white
        case .destructive: return .red
        case .plain: return Color.conduitAccent
        }
    }

    private func background(_ button: RichButton) -> Color {
        switch button.style {
        case .primary: return Color.conduitAccent
        case .destructive: return Color.red.opacity(0.12)
        case .plain: return Color.conduitAccent.opacity(0.12)
        }
    }

    private func perform(_ button: RichButton) {
        // A confirmation can be answered after the row's gate closed (a draft
        // typed beside the iPad's popover, a number changed): check it again.
        // Hermes may have turned busy or the connection dropped meanwhile too.
        if button.action == .send || button.action == .tap {
            let composerEmpty = context?.composer?.isEmpty ?? true
            guard composerEmpty, context?.canSend ?? false, button.action == .send || numbersFit else {
                Haptics.error()
                return
            }
        }
        switch button.action {
        case .open:
            if let url = button.openURL { openURL(url) }
        case .copy:
            UIPasteboard.general.string = button.target
            UIAccessibility.post(notification: .announcement, argument: AppLocalization.string("Copied"))
        case .send:
            guard let context, context.canSend, let target = button.target else { return }
            context.send(target)
        case .run:
            // Its place is known only to the row (a confirmed run button goes through this).
            if let index = buttons.firstIndex(of: button) { run?(index) }
        case .tap:
            guard let context, context.canSend, let tap = context.tap, let id = button.id else { return }
            let key = RichCardTapMemory.key(card: card, button: id, chat: context.chat)
            let body: [String: Any] = ["card": jsonObject(card.normalizedJSON) ?? [:], "action": id,
                                       "values": fieldValues]
            let message = RichCardActionContext.message(label: button.label, title: card.title)
            taps.set(key, .sending)
            Task { @MainActor in
                do {
                    try await tap(body, message)
                    RichCardTapMemory.shared.set(key, .sent)
                } catch {
                    RichCardTapMemory.shared.set(key, nil)
                    Haptics.error()
                    UIAccessibility.post(notification: .announcement,
                                         argument: AppLocalization.string("Failed to send: \(error.localizedDescription)"))
                }
            }
        }
    }

    /// The card's fields as the user left them, each from its starting value.
    private var fieldValues: [String: String] {
        var all: [String: String] = [:]
        for section in card.sections {
            for element in section.elements {
                guard let field = element.field else { continue }
                let value = values[field.id] ?? field.startingValue
                all[field.id] = field.input == .number ? field.numberText(value) ?? value : value
            }
        }
        return all
    }

    private func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
