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
    /// Visual hints on the plotted segments, never a numerical root count.
    let crossings: [Sample]
    private let adjustedXs: [Double]?
    let xDomain: ClosedRange<Double>
    let yDomain: ClosedRange<Double>
    let hasGaps: Bool
    let isolated: Set<Int>

    init(node: JSON, scope: ViewFormula.Scope, sliderRange: ClosedRange<Double>? = nil, draggableID: String? = nil) {
        let low = node["min"].double ?? 0
        let high = node["max"].double ?? 1
        let span = high - low
        let count = IntelligentLayout.plotSamples
        var points: [Sample] = []
        var segments: [Int: Int] = [:]
        var nextSegment = 0
        var missing = false
        let valid = low.isFinite && high.isFinite && span.isFinite && span > 0
        let domain: ClosedRange<Double> = valid ? low...high : 0...1
        xDomain = domain
        var xs: [Double] = []
        if valid {
            let last = count - 1
            xs = (0..<count).map { index -> Double in
                if index == last { return high }
                return low + span * Double(index) / Double(last)
            }
        }
        var horizontal: (name: String, value: Double)?
        var hits: [Sample] = []
        let lines = node["series"].array
        if valid, let id = draggableID, id != "x", let range = sliderRange,
           case .number(let height)? = scope.value(of: id), range.contains(height),
           lines.count == 2, let line = lines.first(where: { $0["y"]["="].string?.trimmingCharacters(in: .whitespacesAndNewlines) == id }),
           let lineName = line["name"].string, let other = lines.first(where: { $0["name"].string != lineName }),
           let expression = other["y"]["="].string, let tree = ViewFormula.inlineExpression(expression) {
            horizontal = (lineName, height)
            hits = Self.markers(tree, at: height, scope: scope, domain: domain, xs: &xs)
        }
        crossings = hits
        adjustedXs = horizontal == nil ? nil : xs
        if valid {
            for series in node["series"].array.prefix(2) {
                guard let name = series["name"].string, let source = series["y"]["="].string,
                      let tree = ViewFormula.inlineExpression(source) else { missing = true; continue }
                // A bare slider binding does not depend on x. Read it once per drag.
                let constant = horizontal?.name == name ? horizontal?.value : nil
                var start = true
                for (index, x) in xs.enumerated() {
                    guard let y = constant ?? scope.ordinate(of: tree, at: x) else {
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

    // Only mark lines and quadratics, optionally folded with abs. A change of
    // sign alone cannot distinguish an intersection from a jump or a pole.
    private struct Polynomial {
        let a, b, c: Double

        func product(_ rhs: Polynomial) -> Polynomial? {
            guard (a == 0 || (rhs.a == 0 && rhs.b == 0)),
                  (rhs.a == 0 || (a == 0 && b == 0)) else { return nil }
            return Polynomial(a: a * rhs.c + b * rhs.b + c * rhs.a,
                              b: b * rhs.c + c * rhs.b, c: c * rhs.c)
        }

        static func read(_ node: ViewFormula.Node) -> Polynomial? {
            switch node {
            case .value(.number(let n)): return Polynomial(a: 0, b: 0, c: n)
            case .name("x"): return Polynomial(a: 0, b: 1, c: 0)
            case .unary("-", let child):
                guard let p = read(child) else { return nil }
                return Polynomial(a: -p.a, b: -p.b, c: -p.c)
            case .binary(let op, let left, let right):
                guard let l = read(left), let r = read(right) else { return nil }
                switch op {
                case "+": return Polynomial(a: l.a + r.a, b: l.b + r.b, c: l.c + r.c)
                case "-": return Polynomial(a: l.a - r.a, b: l.b - r.b, c: l.c - r.c)
                case "*": return l.product(r)
                default: return nil
                }
            case .call("pow", let args):
                guard args.count == 2, case .value(.number(2)) = args[1], let p = read(args[0]) else { return nil }
                return p.product(p)
            default: return nil
            }
        }

        func roots(at level: Double) -> [Double] {
            let k = c - level
            if a == 0 { return b == 0 ? [] : [-k / b] }
            let d = b * b - 4 * a * k
            guard d.isFinite, d >= 0 else { return [] }
            if d == 0 { return [-b / (2 * a)] }
            let q = -0.5 * (b + (b < 0 ? -d.squareRoot() : d.squareRoot()))
            return [q / a, k / q]
        }
    }

    private static func markers(_ tree: ViewFormula.Node, at level: Double, scope: ViewFormula.Scope,
                                domain: ClosedRange<Double>, xs: inout [Double]) -> [Sample] {
        let folded: Bool
        let polynomial: Polynomial?
        if case .call("abs", let args) = tree, let inner = args.first {
            folded = true
            polynomial = Polynomial.read(inner)
        } else {
            folded = false
            polynomial = Polynomial.read(tree)
        }
        guard let p = polynomial, p.a.isFinite, p.b.isFinite, p.c.isFinite else { return [] }
        var roots = folded && level < 0 ? [] : p.roots(at: level)
        if folded && level > 0 { roots += p.roots(at: -level) }
        let verified = Set(roots.filter { x in
            guard domain.contains(x), let y = scope.ordinate(of: tree, at: x) else { return false }
            return abs(y - level) <= 1e-10 * max(1, abs(level))
        })
        // Keep the 81-point budget and a shared grid. Reserve exact positions
        // for corners, the vertex and verified intersections, even off-grid.
        var anchors = verified
        if p.a != 0 { anchors.insert(-p.b / (2 * p.a)) }
        if folded { anchors.formUnion(p.roots(at: 0)) }
        for x in anchors.filter({ $0.isFinite && domain.contains($0) }).sorted() where !xs.contains(x) {
            let candidates = xs.indices.dropFirst().dropLast().filter { !anchors.contains(xs[$0]) }
            if let i = candidates.min(by: { abs(xs[$0] - x) < abs(xs[$1] - x) }) {
                xs[i] = x
            }
        }
        xs.sort()
        return xs.enumerated().compactMap { i, x in
            verified.contains(x) ? Sample(series: "", segment: 0, index: i, x: x, y: level) : nil
        }
    }

    func readings(at x: Double) -> [Sample] {
        guard x.isFinite, xDomain.contains(x) else { return [] }
        if let xs = adjustedXs, let index = xs.indices.min(by: { abs(xs[$0] - x) < abs(xs[$1] - x) }) {
            return samples.filter { $0.index == index }
        }
        let fraction = (x - xDomain.lowerBound) / (xDomain.upperBound - xDomain.lowerBound)
        let index = Int((fraction * Double(IntelligentLayout.plotSamples - 1)).rounded())
        return samples.filter { $0.index == index }
    }
}
