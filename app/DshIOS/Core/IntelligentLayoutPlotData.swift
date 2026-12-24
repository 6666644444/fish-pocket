import Foundation

/// Immutable and reused while a reader explores a graph. An invalid ordinate breaks
/// that series; a nearby finite sample must never impersonate a missing value.
struct IntelligentLayoutPlotData {
    struct Sample: Identifiable {
        let series: String
        let segment: Int
        let index: Int
        let x: Double
        let y: Double
        var id: Int { segment * IntelligentLayout.plotSamples + index }
    }

    let samples: [Sample]
    let xDomain: ClosedRange<Double>
    let yDomain: ClosedRange<Double>
    let hasGaps: Bool
    let isolated: Set<Int>

    init(node: JSON, scope: ViewFormula.Scope, sliderRange: ClosedRange<Double>? = nil) {
        let low = node["min"].double ?? 0
        let high = node["max"].double ?? 1
        let span = high - low
        let count = IntelligentLayout.plotSamples
        var points: [Sample] = []
        var segments: [Int: Int] = [:]
        var nextSegment = 0
        var missing = false
        let valid = low.isFinite && high.isFinite && span.isFinite && span > 0
        xDomain = valid ? low...high : 0...1
        if valid {
            for series in node["series"].array.prefix(2) {
                guard let name = series["name"].string, let source = series["y"]["="].string,
                      let tree = ViewFormula.inlineExpression(source) else { missing = true; continue }
                var start = true
                for index in 0..<count {
                    let x = index == count - 1 ? high : low + span * Double(index) / Double(count - 1)
                    guard let y = scope.ordinate(of: tree, at: x) else {
                        start = true
                        missing = true
                        continue
                    }
                    if start { nextSegment += 1; start = false }
                    segments[nextSegment, default: 0] += 1
                    points.append(Sample(series: name, segment: nextSegment, index: index, x: x, y: y))
                }
            }
        }
        samples = points
        hasGaps = missing || !valid
        isolated = Set(segments.compactMap { $0.value == 1 ? $0.key : nil })
        var ys = points.map(\.y)
        // Keep the vertical axis steady while a horizontal line moves.
        if let sliderRange, !ys.isEmpty {
            ys.append(sliderRange.lowerBound)
            ys.append(sliderRange.upperBound)
        }
        if let minimum = ys.min(), let maximum = ys.max() {
            // Pad by the visible variation. A large vertical offset should not
            // flatten a trend. A constant function still needs a nonempty domain.
            let spread = maximum > minimum ? maximum - minimum : max(abs(minimum) * 0.05, 1e-9)
            let padding = max(spread * 0.08, max(minimum.ulp, maximum.ulp) * 2)
            yDomain = (minimum - padding)...(maximum + padding)
        } else {
            yDomain = -1...1
        }
    }

    func readings(at x: Double) -> [Sample] {
        guard x.isFinite, xDomain.contains(x) else { return [] }
        let fraction = (x - xDomain.lowerBound) / (xDomain.upperBound - xDomain.lowerBound)
        let index = Int((fraction * Double(IntelligentLayout.plotSamples - 1)).rounded())
        return samples.filter { $0.index == index }
    }
}
