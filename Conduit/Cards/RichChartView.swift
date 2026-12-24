//
//  RichChartView.swift
//  Conduit
//
//  A chart Hermes shows, drawn with Swift Charts: a chart card's, and one
//  inside a composed card, where its values may follow the card's state.
//  Holding a finger on a plot reads out the values under it; VoiceOver hears
//  them all. The desktop draws the same kinds (components/CardChart.tsx).
//

import Charts
import SwiftUI

struct RichChartView: View {
    let chart: RichChart

    @ScaledMetric(relativeTo: .body) private var plotHeight: CGFloat = 210
    @ScaledMetric(relativeTo: .body) private var pieSize: CGFloat = 150
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 26
    /// The label a finger holds, by its place.
    @State private var held: String?
    /// Where along a scatter's x axis a finger is.
    @State private var heldAcross: Double?

    /// One value of a chart, at its label's place.
    private struct Point: Identifiable {
        let id: String
        let place: Int
        let line: Int
        let value: Double

        /// The label's place as the axis names it: labels can repeat (M, T,
        /// W, T, F), and one name would be one place.
        var key: String { String(place) }
    }

    var body: some View {
        // A pie of nothing but zeros has no slices, so it's drawn as bars.
        if chart.kind == .pie || chart.kind == .donut, (chart.series.first?.values.reduce(0, +) ?? 0) > 0 {
            pie
        } else {
            drawn
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: spokenSummary))
        }
    }

    @ViewBuilder
    private var drawn: some View {
        switch chart.kind {
        case .heatmap:
            heatmap
        case .scatter where chart.series.count > 1:
            scatter.frame(height: plotHeight)
        default:
            plot.frame(height: plotHeight)
        }
    }

    // Plain strings, not catalog keys: Charts uses them only to tell the
    // marks' values apart.
    private static let labelName = "Label"
    private static let seriesName = "Series"
    private var valueName: String { chart.unit ?? "Value" }

    private var unit: String { chart.unit.map { " \($0)" } ?? "" }

    private func written(_ value: Double) -> String {
        // Four decimals, or three digits where they'd all be zeros.
        let isTiny = value != 0 && abs(value) < 0.0001
        return value.formatted(.number.precision(isTiny ? .significantDigits(1...3) : .fractionLength(0...4))
            .locale(AppLocalization.formattingLocale)) + unit
    }

    /// Every series' values with their labels, for VoiceOver.
    private var spokenSummary: String {
        chart.series.map { series -> String in
            let values = zip(chart.labels, series.values)
                .map { "\($0.0) \(written($0.1))" }
                .joined(separator: ", ")
            return series.name.map { "\($0): \(values)" } ?? values
        }
        .joined(separator: "; ")
    }

    /// Each series' name as the legend shows it, told apart when two have
    /// the same.
    private var names: [String] {
        var seen: Set<String> = []
        return chart.series.enumerated().map { place, series in
            let given = series.name ?? "\(place + 1)"
            var name = given, number = place + 1
            while !seen.insert(name).inserted {
                name = "\(given) (\(number))"
                number += 1
            }
            return name
        }
    }

    private func points(_ lines: Range<Int>) -> [Point] {
        lines.flatMap { line in
            chart.series[line].values.enumerated().map { place, value in
                Point(id: "\(line)-\(place)", place: place, line: line, value: value)
            }
        }
    }

    // MARK: Lines and bars

    private var isSingle: Bool { chart.series.count == 1 || chart.kind == .range }

    // In parts, each with its types written out: the compiler gives up on
    // the whole chart as one expression.
    private var plot: some View {
        let names = names
        let colors: [Color] = names.indices.map { Self.color($0) }
        let base = Chart { plotMarks(names: names) }
            .chartForegroundStyleScale(domain: names, range: colors)
            .chartLegend(isSingle ? Visibility.hidden : Visibility.visible)
        return base
            .chartXScale(domain: places)
            .chartXAxis { labelAxis(every: (chart.labels.count + 7) / 8) }
            .chartXSelection(value: $held)
            .chartYAxisLabel {
                if let unit = chart.unit {
                    Text(verbatim: unit)
                }
            }
    }

    /// The labels' places, as the axis names them.
    private var places: [String] { chart.labels.indices.map { String($0) } }

    @ChartContentBuilder
    private func plotMarks(names: [String]) -> some ChartContent {
        let count: Int = chart.series.count
        switch chart.kind {
        case .waterfall:
            waterfallMarks
        case .range:
            rangeMarks
        case .combo:
            barMarks(points(0..<1), names: names, beside: false)
            lineMarks(points(1..<count), names: names)
        case .bar:
            barMarks(points(0..<count), names: names, beside: true)
        case .stacked:
            barMarks(points(0..<count), names: names, beside: false)
        case .area:
            areaMarks(points(0..<count), names: names)
        case .line:
            lineMarks(points(0..<count), names: names)
        case .histogram, .pie, .donut, .scatter, .heatmap:
            histogramMarks
        }
        if let place = heldPlace {
            rule(at: String(place), places: [place])
        }
    }

    /// The labels under the plot, by their places: every one, or as many as
    /// there's room for.
    private func labelAxis(every step: Int) -> some AxisContent {
        AxisMarks(values: stride(from: 0, to: chart.labels.count, by: max(1, step)).map { String($0) }) { value in
            AxisValueLabel {
                if let place = value.as(String.self).flatMap(Int.init), chart.labels.indices.contains(place) {
                    Text(verbatim: chart.labels[place]).lineLimit(1)
                }
            }
        }
    }

    private var heldPlace: Int? {
        held.flatMap(Int.init).flatMap { chart.labels.indices.contains($0) ? $0 : nil }
    }

    /// The line through what a finger holds, with its values.
    private func rule(at across: some Plottable, places: [Int]) -> some ChartContent {
        RuleMark(x: .value(Self.labelName, across))
            .foregroundStyle(Color.secondary.opacity(0.4))
            .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                readout(places)
            }
    }

    /// The color a series' marks wear where more than one is told apart.
    private func dot(_ line: Int) -> Color? {
        switch chart.kind {
        case .heatmap: nil
        case .scatter where chart.series.count > 1: line == 0 || chart.series.count == 2 ? nil : Self.color(line - 1)
        default: isSingle ? nil : Self.color(line)
        }
    }

    /// The values at a label, or at the few a scatter has there, beside the finger.
    private func readout(_ places: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(places.prefix(4), id: \.self) { place in
                values(at: place)
            }
            if places.count > 4 {
                Text(verbatim: AppLocalization.string("\(places.count - 4) more", table: .chat)).foregroundStyle(.secondary)
            }
        }
        .scaledFont(.caption)
        .monospacedDigit()
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.thickMaterial))
    }

    private func values(at place: Int) -> some View {
        let names = names
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: chart.labels[place]).foregroundStyle(.secondary)
            ForEach(Array(chart.series.enumerated()), id: \.offset) { line, series in
                HStack(spacing: 5) {
                    if let color = dot(line) {
                        Circle().fill(color).frame(width: 7, height: 7)
                    }
                    if chart.series.count > 1 {
                        Text(verbatim: names[line]).foregroundStyle(.secondary)
                    }
                    Text(verbatim: written(series.values[place])).fontWeight(.semibold)
                }
            }
            if chart.kind == .waterfall, let changes = chart.series.first?.values {
                Text(verbatim: "= " + written(changes.prefix(place + 1).reduce(0, +))).foregroundStyle(.secondary)
            }
        }
    }

    @ChartContentBuilder
    private func barMarks(_ points: [Point], names: [String], beside: Bool) -> some ChartContent {
        if isSingle {
            ForEach(points) { point in
                BarMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .foregroundStyle(Color.conduitAccent)
                    .cornerRadius(4)
            }
        } else if beside {
            ForEach(points) { point in
                BarMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .foregroundStyle(by: .value(Self.seriesName, names[point.line]))
                    .position(by: .value(Self.seriesName, names[point.line]))
                    .cornerRadius(4)
            }
        } else {
            ForEach(points) { point in
                BarMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .foregroundStyle(by: .value(Self.seriesName, names[point.line]))
                    .cornerRadius(2)
            }
        }
    }

    @ChartContentBuilder
    private func areaMarks(_ points: [Point], names: [String]) -> some ChartContent {
        if isSingle {
            ForEach(points) { point in
                AreaMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(Color.conduitAccent.opacity(0.2))
            }
        } else {
            // Over one another, not on top: `stacked` is the kind that adds up.
            ForEach(points) { point in
                AreaMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value), stacking: .unstacked)
                    .interpolationMethod(.monotone)
                    .foregroundStyle(by: .value(Self.seriesName, names[point.line]))
                    .opacity(0.15)
            }
        }
        lineMarks(points, names: names)
    }

    @ChartContentBuilder
    private func lineMarks(_ points: [Point], names: [String]) -> some ChartContent {
        if isSingle {
            ForEach(points) { point in
                LineMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(Color.conduitAccent)
            }
        } else {
            ForEach(points) { point in
                LineMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(by: .value(Self.seriesName, names[point.line]))
            }
        }
        // A dot at each value while they're few, and where one alone has no line.
        if chart.labels.count <= 12 {
            ForEach(points) { point in
                PointMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value))
                    .symbolSize(28)
                    .foregroundStyle(isSingle ? Color.conduitAccent : Self.color(point.line))
            }
        }
    }

    @ChartContentBuilder
    private var histogramMarks: some ChartContent {
        ForEach(points(0..<1)) { point in
            BarMark(x: .value(Self.labelName, point.key), y: .value(valueName, point.value), width: .ratio(0.96))
                .foregroundStyle(Color.conduitAccent)
        }
    }

    @ChartContentBuilder
    private var rangeMarks: some ChartContent {
        ForEach(points(0..<1)) { point in
            let other = chart.series.count > 1 ? chart.series[1].values[point.place] : point.value
            BarMark(x: .value(Self.labelName, point.key), yStart: .value(valueName, min(point.value, other)),
                    yEnd: .value(valueName, max(point.value, other)), width: .ratio(0.35))
                .foregroundStyle(Color.conduitAccent)
                .cornerRadius(5)
        }
    }

    /// Each change from where the ones before it left off.
    @ChartContentBuilder
    private var waterfallMarks: some ChartContent {
        let steps = chart.runningTotals
        ForEach(points(0..<1)) { point in
            BarMark(x: .value(Self.labelName, point.key), yStart: .value(valueName, steps[point.place].from),
                    yEnd: .value(valueName, steps[point.place].to), width: .ratio(0.6))
                .foregroundStyle(Self.color(point.value < 0 ? 1 : 0))
                .cornerRadius(3)
        }
    }

    // MARK: Scatter

    /// The first series across, the others up.
    private var scatter: some View {
        let single: Bool = chart.series.count == 2
        let shown: [String] = Array(names.dropFirst())
        let colors: [Color] = shown.indices.map { single ? Color.conduitAccent : Self.color($0) }
        let up: String = [single ? chart.series[1].name : nil, chart.unit].compactMap { $0 }.joined(separator: ", ")
        let base = Chart { scatterMarks(names: names) }
            .chartForegroundStyleScale(domain: shown, range: colors)
            .chartLegend(single ? Visibility.hidden : Visibility.visible)
        return base
            .chartXSelection(value: $heldAcross)
            .chartXScale(domain: .automatic(includesZero: false))
            .chartYScale(domain: .automatic(includesZero: false))
            .chartXAxisLabel { Text(verbatim: chart.series[0].name ?? "") }
            .chartYAxisLabel { Text(verbatim: up) }
    }

    /// The point nearest the finger, sideways.
    private var nearPlace: Int? {
        guard let at = heldAcross else { return nil }
        let across: [Double] = chart.series[0].values
        return across.indices.min { abs(across[$0] - at) < abs(across[$1] - at) }
    }

    @ChartContentBuilder
    private func scatterMarks(names: [String]) -> some ChartContent {
        let across: [Double] = chart.series[0].values
        // Points can share an x: each is read out.
        let held: Double? = nearPlace.map { across[$0] }
        ForEach(points(1..<chart.series.count)) { point in
            PointMark(x: .value(Self.labelName, across[point.place]), y: .value(valueName, point.value))
                .symbolSize(across[point.place] == held ? 110 : 60)
                .foregroundStyle(by: .value(Self.seriesName, names[point.line]))
        }
        if let held {
            rule(at: held, places: across.indices.filter { across[$0] == held })
        }
    }

    // MARK: Heatmap

    /// A row for each series, stronger where there's more.
    private var heatmap: some View {
        let all: [Double] = chart.series.flatMap(\.values)
        let low: Double = all.min() ?? 0, high: Double = all.max() ?? 0
        let rows: [String] = chart.series.indices.map { String($0) }
        return VStack(alignment: .leading, spacing: 8) {
            Chart { heatmapMarks(low: low, high: high) }
                .chartXSelection(value: $held)
                .chartXScale(domain: places)
                .chartYScale(domain: rows)
                .chartXAxis { labelAxis(every: (chart.labels.count + 7) / 8) }
                .chartYAxis { rowAxis }
                .frame(height: rowHeight * CGFloat(chart.series.count) + 24)
            HStack(spacing: 6) {
                Text(verbatim: written(low))
                Capsule()
                    .fill(LinearGradient(colors: [Color.conduitAccent.opacity(0.08), Color.conduitAccent], startPoint: .leading, endPoint: .trailing))
                    .frame(width: 60, height: 8)
                Text(verbatim: written(high))
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ChartContentBuilder
    private func heatmapMarks(low: Double, high: Double) -> some ChartContent {
        ForEach(points(0..<chart.series.count)) { point in
            RectangleMark(x: .value(Self.labelName, point.key), y: .value(Self.seriesName, String(point.line)),
                          width: .ratio(0.94), height: .ratio(0.9))
                .foregroundStyle(Color.conduitAccent.opacity(Self.strength(point.value, low: low, high: high)))
                .cornerRadius(3)
        }
        if let place = heldPlace {
            rule(at: String(place), places: [place])
        }
    }

    private static func strength(_ value: Double, low: Double, high: Double) -> Double {
        guard high > low else { return 0.6 }
        let part: Double = (value - low) / (high - low)
        return 0.08 + 0.92 * part
    }

    /// The rows' names; one row alone needs no number.
    private var rowAxis: some AxisContent {
        let rows: [String] = chart.series.count > 1 ? names : [chart.series.first?.name ?? ""]
        return AxisMarks(position: .leading) { value in
            AxisValueLabel {
                if let line = value.as(String.self).flatMap(Int.init), rows.indices.contains(line) {
                    Text(verbatim: rows[line]).lineLimit(1)
                }
            }
        }
    }

    // MARK: Pie

    private var pie: some View {
        let values = chart.series.first?.values ?? []
        let total = values.reduce(0, +)
        return HStack(alignment: .center, spacing: 16) {
            Chart(Array(values.enumerated()), id: \.offset) { index, value in
                SectorMark(angle: .value(valueName, value), innerRadius: .ratio(chart.kind == .donut ? 0.58 : 0),
                           angularInset: values.contains(total) ? 0 : 1)
                    .foregroundStyle(Self.color(index))
                    .cornerRadius(2)
            }
            .frame(width: pieSize, height: pieSize)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(zip(chart.labels, values).enumerated()), id: \.offset) { index, slice in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Self.color(index))
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(verbatim: slice.0)
                            .scaledFont(.caption)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Text(verbatim: share(slice.1, of: total))
                            .scaledFont(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    // A slice's label, value and share, for VoiceOver.
                    .accessibilityLabel(Text(verbatim: "\(slice.0) \(written(slice.1)), \(share(slice.1, of: total))"))
                }
            }
        }
    }

    private func share(_ value: Double, of total: Double) -> String {
        (value / total).formatted(.percent.precision(.fractionLength(0)).locale(AppLocalization.formattingLocale))
    }

    /// The series' and the slices' colors, which the legend's dots match, in
    /// an order that keeps neighbors apart. Past them all is one gray.
    private static let palette: [Color] = [.blue, .orange, .teal, .yellow, .pink, .green, .purple, .red, .indigo, .mint, .brown, .cyan]
    private static func color(_ place: Int) -> Color { palette.indices.contains(place) ? palette[place] : .gray }
}
