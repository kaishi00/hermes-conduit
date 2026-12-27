//
//  WorkstreamsStory.swift
//  Conduit
//
//  The Workstreams guide's drawing, as Eric picked it for the iPhone (Bar,
//  2026-12-25): two messages sent at different times each drop into the bar
//  over the composer under a name of their own, one is opened and changed
//  while the other goes on, and two answers come back, each by itself. It
//  must never read as one message split into parts.
//
//  One clock: `scene(t)` draws the moment `t`, in seconds. Conduit for
//  desktop tells the same story its own way (state/orbitStory.ts).
//

import SwiftUI

enum WorkstreamsStoryTime {
    static let end = 8.8
    /// Under Reduce Motion: these moments as still pictures, changed in place.
    /// One is your word arriving in the toast, before it shrinks into it.
    static let stills: [Double] = [1, 2.65, 3.55, 4.65, 5.54, 6.4, 7.6, end]
    static let stillLasts: Duration = .milliseconds(1500)
    /// You go back into the toast, and your word arrives.
    static let word = (4.7, 5.6)
    static let told = 5.75

    struct Job: Equatable {
        /// Its message, its place in the bar, its answer.
        let on: Double
        let go: Double
        let back: Double
    }

    /// The first asked, then the one asked while it runs.
    static let jobs = [Job(on: 0.2, go: 1.1, back: 6.5), Job(on: 2.9, go: 3.7, back: 7.8)]

    static func out(_ p: Double) -> Double { 1 - pow(1 - p, 3) }
    static func inOut(_ p: Double) -> Double { p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2 }
    static func part(_ t: Double, _ from: Double, _ to: Double, _ ease: (Double) -> Double = out) -> Double {
        ease(min(1, max(0, (t - from) / (to - from))))
    }

    static func mix(_ a: Double, _ b: Double, _ p: Double) -> Double { a + (b - a) * p }

    /// A cubic curve's place at `p`.
    static func curve(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ p: Double) -> Double {
        let ab = mix(a, b, p), bc = mix(b, c, p), cd = mix(c, d, p)
        return mix(mix(ab, bc, p), mix(bc, cd, p), p)
    }
}

/// The story's own seconds. A late frame doesn't skip a part of it.
final class WorkstreamsStoryClock {
    private(set) var time = 0.0
    private var last: Date?

    func time(at date: Date) -> Double {
        if let last { time = min(WorkstreamsStoryTime.end, time + min(0.05, max(0, date.timeIntervalSince(last)))) }
        last = date
        return time
    }

    func jump(to time: Double) {
        self.time = time
        last = nil
    }
}

struct WorkstreamsStory<Face: View>: View {
    private typealias T = WorkstreamsStoryTime

    let botName: String
    /// It has played: its end, to look at.
    let rests: Bool
    /// Its two names can be opened, to look inside.
    let onOpen: ((Int) -> Void)?
    let onEnd: () -> Void
    /// The bot's face at a size.
    @ViewBuilder let face: (CGFloat) -> Face

    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock = WorkstreamsStoryClock()
    @State private var still = 0
    @State private var hasEnded = false
    @State private var width = 0.0
    /// Each piece's own width, measured on copies nobody sees.
    @State private var widths: [String: Double] = [:]

    private var height: Double { 122 }
    private var barTop: Double { 82 }

    private var names: [String] {
        [AppLocalization.string("Internet plans", table: .bots), AppLocalization.string("Wedding toast", table: .bots)]
    }

    private var asks: [String] {
        [AppLocalization.string("Compare home internet plans", table: .bots), AppLocalization.string("Also, help me draft a toast", table: .bots)]
    }

    private var answers: [String] {
        [AppLocalization.string("Internet plans: fiber costs least", table: .bots),
         AppLocalization.string("Wedding toast: ready, under a minute", table: .bots)]
    }

    private let askedAt = ["9:40", "9:52"]
    private let backAt = ["9:58", "10:04"]

    var body: some View {
        Color.clear
            .frame(height: 122)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = Double($0) }
            .overlay(alignment: .topLeading) { if width > 0 { drawing } }
            .background(alignment: .topLeading) { measures }
            // The bar's one line of names; the words over it scale fully.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .accessibilityElement(children: onOpen == nil ? .ignore : .contain)
            .accessibilityLabel(AppLocalization.string("Example: you ask \(botName) to compare internet plans. While that runs, you send another message about a wedding toast, which gets its own workstream. You go back into it to keep it under a minute, and each one reports by itself.", table: .bots))
            .task(id: reduceMotion) { await playStills() }
    }

    @ViewBuilder
    private var drawing: some View {
        if rests || hasEnded {
            scene(T.end)
        } else if reduceMotion {
            // A cross-fade between pictures: nothing travels.
            ZStack { scene(T.stills[still]).id(still).transition(.opacity) }
        } else {
            TimelineView(.animation) { context in
                let now = clock.time(at: context.date)
                scene(now)
                    .onChange(of: now >= T.end) { _, over in if over { ended() } }
            }
        }
    }

    private func playStills() async {
        guard reduceMotion, !rests, !hasEnded else { return }
        for next in T.stills.indices.dropFirst() {
            try? await Task.sleep(for: T.stillLasts)
            guard !Task.isCancelled else { return }
            withAnimation(ConduitMotion.settle) { still = next }
        }
        ended()
    }

    private func ended() {
        guard !hasEnded else { return }
        hasEnded = true
        onEnd()
    }

    // MARK: - A moment

    private func scene(_ t: Double) -> some View {
        ZStack(alignment: .topLeading) {
            Text(AppLocalization.string("Example", table: .bots))
                .scaledFont(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .offset(x: 2)
                .opacity(T.part(t, 0, 0.5))
            job(0, at: t)
            job(1, at: t)
            edges(at: t)
            word(at: t)
        }
        .frame(width: CGFloat(width), height: CGFloat(height), alignment: .topLeading)
    }

    /// Where the two names stand: beside Main, the newest first.
    private struct Slots {
        let left: Double
        let widths: [Double]
    }

    private var gap: Double { 4 }

    private var slots: Slots {
        let left = (widths["main"] ?? 66) + 2
        let right = width - (widths["all"] ?? 28) - 8
        let room = max(0, right - left - gap)
        let own = [widths["name0"] ?? 0, widths["name1"] ?? 0]
        let spare = room - own[0] - own[1]
        // Long names share the bar, cut short, as the app's own do.
        guard spare >= 16 else { return Slots(left: left, widths: [room / 2, room / 2]) }
        let pad = min(21, spare / 2)
        return Slots(left: left, widths: own.map { $0 + pad })
    }

    @ViewBuilder
    private func job(_ n: Int, at t: Double) -> some View {
        let job = T.jobs[n]
        let slots = slots
        let sent = T.part(t, job.on, job.on + 0.4)
        let drop = T.part(t, job.go, job.go + 0.75, T.inOut)
        let rise = T.mix(12, 0, T.part(t, job.on, job.on + 0.5))
        let askWidth = min(width - 40, (widths["ask\(n)"] ?? 0) + 26)
        // The first moves along as the second one comes in before it.
        let moved = T.part(t, T.jobs[1].go - 0.25, T.jobs[1].go + 0.3, T.inOut)
        let x1 = n == 1 ? slots.left : T.mix(slots.left, slots.left + slots.widths[1] + gap, moved)
        let x = T.mix(width - askWidth, x1, drop)
        let w = max(1, T.mix(askWidth, slots.widths[n], drop))
        let y = T.mix(22 + rise, barTop, drop)
        let settled = T.part(t, job.go + 0.4, job.go + 1)
        let named = T.part(t, job.go + 0.42, job.go + 0.72)
        let done = T.part(t, job.back, job.back + 0.35)
        let pulse = n == 1 ? T.part(t, T.word.0 - 0.35, T.word.0) * (1 - T.part(t, T.told, T.told + 0.6)) : 0

        ZStack {
            Capsule().fill(Color.primary.opacity(0.09 * settled))
            Capsule().fill(Color.conduitAccent.opacity(0.18 * (1 - settled)))
            Capsule().strokeBorder(Color.conduitAccent.opacity(0.42 * (1 - settled)), lineWidth: 1)
            Capsule().strokeBorder(Color.conduitAccent.opacity(pulse), lineWidth: 2)
            Text(asks[n])
                .scaledFont(.footnote.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 13)
                .opacity(1 - T.part(t, job.go + 0.1, job.go + 0.35))
            name(n, done: done).opacity(named)
        }
        .frame(width: CGFloat(w), height: 34)
        .contentShape(Capsule())
        .modifier(OpensExample(label: names[n], open: onOpen.map { open in { open(n) } }))
        .offset(x: CGFloat(x), y: CGFloat(y))
        .opacity(sent)

        Text(verbatim: askedAt[n])
            .scaledFont(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize()
            .offset(x: CGFloat(width - askWidth - (widths["time"] ?? 24) - 7), y: CGFloat(31 + rise))
            .opacity(sent * (1 - T.part(t, job.go, job.go + 0.3)))

        answer(n, at: t, from: x + w / 2)
    }

    private func name(_ n: Int, done: Double) -> some View {
        HStack(spacing: 6) {
            ZStack {
                Circle().fill(Color.blue).opacity(1 - done)
                Circle().fill(Color.conduitAdaptiveSuccess).opacity(done)
                Image(systemName: "checkmark")
                    .font(.system(size: 6, weight: .black))
                    .foregroundStyle(Color(.systemBackground))
                    .opacity(done)
            }
            .frame(width: 10, height: 10)
            Text(names[n])
                .scaledFont(.footnote.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
    }

    /// Its answer, from its name in the bar to the chat.
    @ViewBuilder
    private func answer(_ n: Int, at t: Double, from middle: Double) -> some View {
        let back = T.jobs[n].back
        let row = 22 + Double(n) * 27
        let way = T.part(t, back + 0.1, back + 0.7, T.inOut)
        let shown = T.part(t, back + 0.6, back + 0.95)
        if way > 0, way < 1 {
            let x = T.curve(middle, middle, 46, 11, way)
            let y = T.curve(barTop, barTop - 22, row + 24, row + 11, way)
            Circle()
                .fill(Color.conduitAccent)
                .frame(width: 6, height: 6)
                .background { Circle().fill(Color.conduitAccent.opacity(0.18)).frame(width: 15, height: 15) }
                .offset(x: CGFloat(x - 3), y: CGFloat(y - 3))
                .opacity(sqrt(sin(way * .pi)))
        }
        HStack(spacing: 7) {
            face(20)
            Text(answers[n]).scaledFont(.footnote).lineLimit(1)
            Text(verbatim: backAt[n]).scaledFont(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: CGFloat(width), alignment: .leading)
        .offset(y: CGFloat(row + T.mix(6, 0, shown)))
        .opacity(shown)
    }

    /// Main and All, where the bar has them.
    @ViewBuilder
    private func edges(at t: Double) -> some View {
        let shown = T.part(t, 1.3, 1.8)
        main.offset(x: CGFloat(T.mix(-14, 0, shown)), y: CGFloat(barTop + 5)).opacity(shown)
        all.offset(x: CGFloat(width - (widths["all"] ?? 28)), y: CGFloat(barTop + 8)).opacity(shown)
    }

    private var main: some View {
        HStack(spacing: 6) {
            face(22)
            Text(AppLocalization.string("Main", table: .bots)).scaledFont(.footnote.weight(.semibold))
        }
        .fixedSize()
    }

    private var all: some View {
        Text(AppLocalization.string("All")).scaledFont(.footnote.weight(.semibold)).foregroundStyle(.secondary).fixedSize()
    }

    private func word(at t: Double) -> some View {
        let slots = slots
        let own = widths["word"] ?? 0
        let there = T.part(t, T.word.0, T.word.1, T.inOut)
        let x = min(max(0, slots.left + slots.widths[1] / 2 - own / 2), max(0, width - own))
        // A still picture has it over the name, not on it: both are read.
        let y = reduceMotion ? barTop - 30 : T.mix(height + 12, barTop + 4, there)
        return wordLabel
            .scaleEffect(CGFloat(T.mix(1, 0.7, T.part(t, T.word.1 - 0.05, T.told))))
            .offset(x: CGFloat(x), y: CGFloat(y))
            .opacity(T.part(t, T.word.0, T.word.0 + 0.2) * (1 - T.part(t, T.told - 0.12, T.told + 0.04)))
            .accessibilityHidden(true)
    }

    private var wordLabel: some View {
        Text(AppLocalization.string("Keep it under a minute", table: .bots))
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background {
                Capsule().fill(LinearGradient(colors: [.conduitUserBubble, .conduitUserBubbleShade], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
    }

    // MARK: - Sizes

    private var measures: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<2, id: \.self) { n in
                Text(asks[n]).scaledFont(.footnote.weight(.medium)).measured("ask\(n)", in: $widths)
                name(n, done: 0).measured("name\(n)", in: $widths)
            }
            Text(verbatim: "10:04").scaledFont(.caption2).measured("time", in: $widths)
            main.measured("main", in: $widths)
            all.measured("all", in: $widths)
            wordLabel.measured("word", in: $widths)
        }
        .hidden()
        .accessibilityHidden(true)
    }
}

private extension View {
    func measured(_ key: String, in widths: Binding<[String: Double]>) -> some View {
        fixedSize().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.wrappedValue[key] = Double($0) }
    }
}

/// A name in the drawing that opens its example, once it can.
private struct OpensExample: ViewModifier {
    let label: String
    let open: (() -> Void)?

    func body(content: Content) -> some View {
        if let open {
            Button {
                Haptics.light()
                open()
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "\(AppLocalization.string("Example", table: .bots)): \(label)"))
        } else {
            content
        }
    }
}

/// A look inside one of the two examples: made-up words, drawn here only.
struct WorkstreamsExampleSheet: View {
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    /// 0: internet plans; 1: the wedding toast.
    let job: Int

    private var title: String {
        job == 0 ? AppLocalization.string("Internet plans", table: .bots) : AppLocalization.string("Wedding toast", table: .bots)
    }

    /// The request, and what came of it: the person's lines first, then the bot's, in turn.
    private var lines: [String] {
        job == 0
            ? [AppLocalization.string("Compare home internet plans for my address.", table: .bots),
               AppLocalization.string("Fiber is $45 a month, with no contract. Cable is $50, then $80 after the first year. I’d take fiber.", table: .bots)]
            : [AppLocalization.string("Also, help me draft a toast for my sister’s wedding.", table: .bots),
               AppLocalization.string("Here’s a first draft. Read out loud, it takes about two minutes.", table: .bots),
               AppLocalization.string("Keep it under a minute.", table: .bots),
               AppLocalization.string("“When we were kids, Mia pushed me off the dock, then jumped in to save me. That’s how she loves people: first the surprise, then the rescue. To Mia and Dan.”", table: .bots)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(AppLocalization.string("Example", table: .bots))
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        if index.isMultiple(of: 2) {
                            Text(line)
                                .scaledFont(.body)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 17)
                                .padding(.vertical, 11)
                                .background {
                                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                                        .fill(LinearGradient(colors: [.conduitUserBubble, .conduitUserBubbleShade], startPoint: .topLeading, endPoint: .bottomTrailing))
                                }
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.leading, 40)
                        } else {
                            Text(line).scaledFont(.body).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
    }
}
