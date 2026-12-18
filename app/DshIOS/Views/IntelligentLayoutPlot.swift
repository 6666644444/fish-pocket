import Charts
import SwiftUI

/// Uses the system chart selection gesture; a zero-distance drag on an overlay would
/// also consume vertical swipes intended for the conversation.
struct IntelligentLayoutPlot: View {
    private let title: String?
    private let xLabel: String
    private let yLabel: String
    private let plot: IntelligentLayoutPlotData
    @State private var selectedX: Double?
    @ScaledMetric(relativeTo: .body) private var preferredHeight: CGFloat = 204

    init(node: JSON, scope: ViewFormula.Scope) {
        title = node["title"].string
        xLabel = node["xLabel"].string ?? "x"
        yLabel = node["yLabel"].string ?? "y"
        plot = IntelligentLayoutPlotData(node: node, scope: scope)
    }

    var body: some View {
        let selected = selectedX.map { plot.readings(at: $0) } ?? []
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(verbatim: title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            if plot.samples.isEmpty {
                Label("暂时无法计算图形", systemImage: "chart.line.downtrend.xyaxis")
                    .font(.footnote).foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100, alignment: .center)
            } else {
                chart(selected)
                    .frame(height: min(300, max(180, preferredHeight)))
                // Reserve the readout while exploring so a tap cannot move the next paragraph.
                Text(verbatim: reading(selected))
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(Palette.secondary)
                    .frame(minHeight: 22, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if plot.hasGaps {
                    Label("部分采样点无法计算，图中已断开。", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(Palette.secondary)
                }
            }
        }
    }

    private func chart(_ selected: [IntelligentLayoutPlotData.Sample]) -> some View {
        Chart {
            ForEach(plot.samples) { point in
                if plot.isolated.contains(point.segment) {
                    PointMark(x: .value(xLabel, point.x), y: .value(yLabel, point.y))
                        .foregroundStyle(by: .value("Series", point.series))
                } else {
                    LineMark(x: .value(xLabel, point.x), y: .value(yLabel, point.y),
                             series: .value("Segment", point.segment))
                        .interpolationMethod(.linear)
                        .foregroundStyle(by: .value("Series", point.series))
                }
            }
            if let first = selected.first {
                RuleMark(x: .value(xLabel, first.x))
                    .foregroundStyle(Palette.secondary.opacity(0.45))
            }
            ForEach(selected) { point in
                PointMark(x: .value(xLabel, point.x), y: .value(yLabel, point.y))
                    .foregroundStyle(by: .value("Series", point.series))
                    .symbolSize(48)
            }
        }
        .chartXScale(domain: plot.xDomain)
        .chartYScale(domain: plot.yDomain)
        .chartXAxisLabel(xLabel)
        .chartYAxisLabel(yLabel)
        .chartLegend(position: .bottom, alignment: .leading, spacing: 8)
        .chartXSelection(value: $selectedX)
        .accessibilityLabel(Text(verbatim: title ?? String(localized: "函数图")))
    }

    private func reading(_ samples: [IntelligentLayoutPlotData.Sample]) -> String {
        guard let first = samples.first else {
            return selectedX == nil ? String(localized: "轻点图线查看数值") : String(localized: "此处没有可用数值")
        }
        let values = samples.map { "\($0.series) \(ViewFormula.Value.number($0.y).shown)" }
        let location = String(localized: "最近采样点") + "  \(xLabel) \(ViewFormula.Value.number(first.x).shown)"
        return ([location] + values).joined(separator: "  ·  ")
    }
}
