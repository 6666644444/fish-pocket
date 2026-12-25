import Charts
import SwiftUI

/// An existing inline slider can control a horizontal line. No expression
/// inversion, cross-card state or tool dispatch is involved.
struct PlotLineControl {
    let id: String
    let range: ClosedRange<Double>
    let step: Double
    let value: Double

    // Translation is cumulative. A second curve may change the Y scale
    // while dragging, so keep both coordinates from the initial touch.
    struct DragStart {
        let value: Double
        let pointsPerUnit: CGFloat
    }

    init?(node: JSON, root: JSON, inputs: [String: JSON]) {
        guard root["type"].string == "stack", node["type"].string == "plot" else { return nil }
        let siblings = root["children"].array
        guard siblings.contains(node) else { return nil }
        let ids = Set(node["series"].array.compactMap { $0["y"]["="].string?.trimmingCharacters(in: .whitespacesAndNewlines) })
        let matches = siblings.filter { item in
            item["type"].string == "slider" && ids.contains(item["id"].string ?? "")
        }
        guard matches.count == 1, let item = matches.first, let id = item["id"].string, id != "x",
              let low = item["min"].double, let high = item["max"].double, low < high,
              (high - low).isFinite, let step = item["step"].double, step > 0, step <= high - low,
              let value = inputs[id]?.double, (low...high).contains(value) else { return nil }
        self.id = id
        self.range = low...high
        self.step = step
        self.value = value
    }

    @MainActor
    func moved(from start: DragStart, by distance: CGFloat) -> Double {
        guard start.value.isFinite, distance.isFinite, start.pointsPerUnit.isFinite, start.pointsPerUnit > 0 else { return value }
        let next = start.value - Double(distance / start.pointsPerUnit)
        guard next.isFinite else { return value }
        return BotViewBody.steppedValue(next, low: range.lowerBound, high: range.upperBound, step: step)
    }
}

/// Uses the system chart selection gesture; a zero-distance drag on an overlay would
/// also consume vertical swipes intended for the conversation.
struct IntelligentLayoutPlot: View {
    private let title: String?
    private let xLabel: String
    private let yLabel: String
    private let plot: IntelligentLayoutPlotData
    private let inputs: Binding<[String: JSON]>?
    private let line: PlotLineControl?
    @GestureState private var origin: PlotLineControl.DragStart? = nil
    @State private var selectedX: Double?
    @ScaledMetric(relativeTo: .body) private var preferredHeight: CGFloat = 204

    init(node: JSON, scope: ViewFormula.Scope, root: JSON = .null, inputs: Binding<[String: JSON]>? = nil) {
        title = node["title"].string
        xLabel = node["xLabel"].string ?? "x"
        yLabel = node["yLabel"].string ?? "y"
        self.inputs = inputs
        let control = inputs.flatMap { PlotLineControl(node: node, root: root, inputs: $0.wrappedValue) }
        line = control
        plot = IntelligentLayoutPlotData(node: node, scope: scope, sliderRange: control?.range, draggableID: control?.id)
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
            ForEach(plot.crossings) { point in
                PointMark(x: .value(xLabel, point.x), y: .value(yLabel, point.y))
                    .foregroundStyle(Color.primary)
                    .symbolSize(54)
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
        .chartOverlay { proxy in
            if let line, let inputs, let anchor = proxy.plotFrame,
               let y = proxy.position(forY: line.value), let bottom = proxy.position(forY: line.range.lowerBound),
               let top = proxy.position(forY: line.range.upperBound), bottom > top {
                GeometryReader { geometry in
                    let frame = geometry[anchor]
                    let scale = (bottom - top) / CGFloat(line.range.upperBound - line.range.lowerBound)
                    // Only the handle takes a drag. The rest of the chart retains
                    // X selection and the transcript's vertical scroll gesture.
                    Image(systemName: "arrow.up.and.down.circle.fill")
                        .font(.system(size: 22, weight: .medium))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .updating($origin) { _, start, _ in
                                if start == nil { start = .init(value: line.value, pointsPerUnit: scale) }
                            }
                            .onChanged { gesture in
                                guard let origin, gesture.translation.height != 0 || origin.value != line.value else { return }
                                let next = line.moved(from: origin, by: gesture.translation.height)
                                guard next != inputs.wrappedValue[line.id]?.double else { return }
                                inputs.wrappedValue[line.id] = .number(next)
                            })
                        .position(x: frame.minX + frame.width * 0.86, y: frame.minY + y)
                        .accessibilityHidden(true) // The existing native slider remains accessible.
                }
            }
        }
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
