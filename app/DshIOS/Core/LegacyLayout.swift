import Foundation

/// Data-only validation and rendering limits for legacy schemaJson fences.
enum LegacyLayout {
    static func parse(_ code: String) -> JSON? {
        guard code.utf8.count <= 128 * 1024, IntelligentLayout.boundedJSON(code, maximumDepth: 32),
              let json = try? JSONDecoder().decode(JSON.self, from: Data(code.utf8)),
              json["componentName"].string != nil else { return nil }
        // Count marks and all grid cells, including empty ones and headers,
        // across the legacy page before constructing any views.
        var nodes = 256
        var cells = 4096
        func admits(_ node: JSON) -> Bool {
            nodes -= 1
            guard nodes >= 0 else { return false }
            let props = node["props"]
            let name = node["componentName"].string ?? ""
            switch name {
            case "TinyGrid", "TinyTable", "Table":
                let columns = props["columns"].array.count
                let rows = props["data"].array.count
                guard columns <= 32, rows <= 512 else { return false }
                cells -= (rows + 1) * max(1, columns)
            case _ where isChart(name):
                // Reject the whole fence when neither the plot nor its data grid
                // fits. MarkdownView can then show and copy the original source.
                guard let plan = chartPlan(kind: name, props: props) else { return false }
                switch plan {
                case .plot(let points): cells -= points.count
                case .table(let keys, let rows): cells -= (rows.count + 1) * keys.count
                }
            default: break
            }
            return cells >= 0 && node["children"].array.allSatisfy(admits)
        }
        return admits(json) ? json : nil
    }

    static func gridCellText(_ value: JSON) -> String {
        if let string = value.string { return string }
        if let number = value.double {
            guard number.isFinite else { return "" }
            return Int(exactly: number).map { String($0) } ?? String(number)
        }
        if let bool = value.bool { return bool ? "✓" : "✗" }
        return ""
    }

    // Leave ample headroom for Charts' tick generation and domain subtraction.
    // Show extreme magnitudes as data instead of clipping or changing their values.
    static func plottable(_ number: Double) -> Bool {
        number.isFinite && (number == 0 || (1e-100...1e100).contains(abs(number)))
    }

    static func isChart(_ name: String) -> Bool {
        name.hasPrefix("TinyHuicharts") || name.hasPrefix("TinyChart")
    }

    static func isLine(_ kind: String) -> Bool {
        kind.contains("Line") || kind.contains("Area")
    }

    static func isPie(_ kind: String) -> Bool {
        kind.contains("Pie") || kind.contains("Ring")
    }

    struct ChartPoint: Identifiable {
        let id: String
        let category: String
        let series: String
        let value: Double
    }

    enum ChartPlan {
        case plot([ChartPoint])
        case table([String], [JSON])
    }

    static func chartPlan(kind: String, props: JSON) -> ChartPlan? {
        let options = props["options"].isNull ? props : props["options"]
        let rows = options["data"].array
        guard !rows.isEmpty, rows.count <= 512 else { return nil }
        let categoryKey = options["xAxis"]["data"].string ?? rows.first?.object.filter { $0.value.string != nil }.keys.sorted().first ?? ""
        var points: [ChartPoint] = []
        collect: for (index, row) in rows.enumerated() {
            let category = row[categoryKey].string ?? row[categoryKey].double.map { "\($0)" } ?? ""
            for (key, value) in row.object.sorted(by: { $0.key < $1.key }) {
                guard key != categoryKey, let number = value.double else { continue }
                points.append(ChartPoint(id: "\(index):\(key)", category: category, series: key, value: number))
                if points.count > 512 { break collect }
            }
        }
        let invalid = points.isEmpty || points.count > 512 || points.contains { !plottable($0.value) }
            || (isPie(kind) && (points.contains { $0.value < 0 } || !points.contains { $0.value > 0 }))
        guard invalid else { return .plot(points) }
        let keys = Set(rows.flatMap { $0.object.keys })
        guard !keys.isEmpty, keys.count <= 24, keys.count * rows.count <= 1024 else { return nil }
        return .table(keys.sorted(), rows)
    }

    static func chartYDomain(lower: Double?, upper: Double?, values: [Double], kind: String = "TinyChartBar") -> ClosedRange<Double> {
        let finite = values.filter { plottable($0) }
        let minimum = finite.min() ?? 0
        let maximum = finite.max() ?? 1
        // Only bars need a zero baseline. A line may show a small change at a
        // large offset, which would disappear if its automatic scale included 0.
        let line = isLine(kind)
        var low = lower.flatMap { plottable($0) ? $0 : nil } ?? (line ? minimum : min(0, minimum))
        var high = upper.flatMap { plottable($0) ? $0 : nil } ?? (line ? maximum : max(0, maximum))
        if low > high { swap(&low, &high) }
        if low == high {
            let padding = max(abs(low) * 0.05, 1)
            low -= padding
            high += padding
        }
        return low...high
    }
}
