import Charts
import SwiftUI

/// Native rendering of the ```schemaJson blocks dsh-genui teaches the model
/// to write: an OpenTiny low-code tree (Page → TinyCard → Text / TinyGrid /
/// TinyHuicharts*). Interactive parts (state, methods, events) stay in the web
/// version; components this renderer does not know show their children.
struct GenUIView: View {
    let node: JSON

    static func parse(_ code: String) -> JSON? {
        guard code.utf8.count <= 128 * 1024, IntelligentLayout.boundedJSON(code, maximumDepth: 32),
              let json = try? JSONDecoder().decode(JSON.self, from: Data(code.utf8)),
              json["componentName"].string != nil else { return nil }
        // TinyGrid eagerly lays out the Cartesian product, even for empty cells.
        // Bound the aggregate across a legacy page, before constructing any views.
        var nodes = 256
        var cells = 4096
        func admits(_ node: JSON) -> Bool {
            nodes -= 1
            guard nodes >= 0 else { return false }
            let props = node["props"]
            switch node["componentName"].string {
            case "TinyGrid", "TinyTable", "Table":
                let columns = props["columns"].array.count
                let rows = props["data"].array.count
                guard columns <= 32, rows <= 512 else { return false }
                cells -= (rows + 1) * max(1, columns)
                guard cells >= 0 else { return false }
            default: break
            }
            return node["children"].array.allSatisfy(admits)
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

    static func chartYDomain(lower: Double?, upper: Double?, values: [Double]) -> ClosedRange<Double> {
        let finite = values.filter { plottable($0) }
        let minimum = min(0, finite.min() ?? 0)
        let maximum = max(0, finite.max() ?? 1)
        var low = lower.flatMap { plottable($0) ? $0 : nil } ?? minimum
        var high = upper.flatMap { plottable($0) ? $0 : nil } ?? maximum
        if low > high { swap(&low, &high) }
        if low == high {
            let padding = max(abs(low) * 0.05, 1)
            low -= padding
            high += padding
        }
        return low...high
    }

    var body: some View {
        GenUINode(node: node)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GenUINode: View {
    let node: JSON

    var body: some View {
        let name = node["componentName"].string ?? ""
        let props = node["props"]
        switch name {
        case "Page", "div", "TinyLayout", "TinyRow", "TinyCol", "section", "Block":
            children(spacing: 10)
        case "TinyCard", "Card":
            VStack(alignment: .leading, spacing: 10) {
                if let title = props["title"].string { Text(title).font(.headline) }
                children(spacing: 10)
            }
            .padding(14)
            .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        case "h1", "h2", "h3", "h4", "h5", "h6":
            Text(text).font(name == "h1" ? .title2.bold() : name == "h2" ? .title3.bold() : .headline)
        case "Text", "span", "p", "TinyText", "label":
            Text(text)
                .font(fontSize(props["style"].string).map { .system(size: $0) } ?? .body)
                .foregroundStyle(props["style"].string?.contains("opacity") == true ? .secondary : .primary)
                .textSelection(.enabled)
        case "TinyGrid", "TinyTable", "Table":
            GridTable(columns: props["columns"].array, rows: props["data"].array)
        case _ where name.hasPrefix("TinyHuicharts") || name.hasPrefix("TinyChart"):
            ChartView(kind: name, options: props["options"].isNull ? props : props["options"])
        case "TinyTag", "Tag":
            Text(text).font(.caption).padding(.horizontal, 8).padding(.vertical, 3).background(Palette.bubble, in: Capsule())
        case "TinyDivider", "hr":
            Divider()
        case "img", "Image", "TinyImage":
            if let src = props["src"].string, let url = MarkdownBlock.imageLink(src) {
                ExternalReplyImage(url: url, alt: props["alt"].string ?? "")
            } else if let alt = props["alt"].string {
                Text(verbatim: alt)
            }
        case "TinyButton", "button", "TinyInput", "TinyForm", "TinySelect":
            Label("可交互内容 · 在网页版中操作", systemImage: "hand.tap").font(.caption).foregroundStyle(.secondary)
        default:
            if node["children"].array.isEmpty && !text.isEmpty { Text(text) } else { children(spacing: 8) }
        }
    }

    private var text: String {
        node["props"]["text"].string ?? node["children"].string ?? node["props"]["content"].string ?? ""
    }

    @ViewBuilder
    private func children(spacing: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let text = node["children"].string {
                Text(text)
            } else {
                ForEach(Array(node["children"].array.enumerated()), id: \.offset) { _, child in GenUINode(node: child) }
            }
        }
    }

    private func fontSize(_ style: String?) -> CGFloat? {
        guard let style, let range = style.range(of: #"font-size:\s*(\d+)px"#, options: .regularExpression) else { return nil }
        return Double(style[range].filter(\.isNumber)).map { min(64, max(11, CGFloat($0) + 1)) }
    }
}

/// Reuse the conversation's web-link handler. Local attachments continue to
/// use ReplyImage, with their existing device and workspace scope.
struct ExternalReplyImage: View {
    let url: URL
    let alt: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { openURL(url) } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: alt.isEmpty ? String(localized: "查看外部图片") : alt)
                    Text(verbatim: url.host ?? "").font(.caption).foregroundStyle(Palette.secondary)
                }
            } icon: { Image(systemName: "photo") }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.link)
    }
}

private struct GridTable: View {
    let columns: [JSON]
    let rows: [JSON]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                        Text(column["title"].string ?? column["field"].string ?? "").font(.subheadline.bold())
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                            Text(cell(row[column["field"].string ?? ""])).font(.subheadline)
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(Color(.systemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private func cell(_ value: JSON) -> String { GenUIView.gridCellText(value) }
}

/// HuiCharts options (`data` rows, `xAxis.data` naming the category field) as Swift Charts.
private struct ChartView: View {
    let kind: String
    let options: JSON

    private struct Point: Identifiable {
        let id: String
        let category: String
        let series: String
        let value: Double
    }

    var body: some View {
        let rows = options["data"].array
        let categoryKey = options["xAxis"]["data"].string ?? rows.first?.object.filter { $0.value.string != nil }.keys.sorted().first ?? ""
        let points: [Point] = rows.enumerated().flatMap { index, row in
            row.object.sorted { $0.key < $1.key }.compactMap { key, value -> Point? in
                guard key != categoryKey, let number = value.double else { return nil }
                return Point(id: "\(index):\(key)", category: row[categoryKey].string ?? row[categoryKey].double.map { "\($0)" } ?? "", series: key, value: number)
            }
        }
        let lower = options["yAxis"]["min"].double
        let upper = options["yAxis"]["max"].double
        let domain = GenUIView.chartYDomain(lower: lower, upper: upper, values: points.map { $0.value })
        let isPie = kind.contains("Pie") || kind.contains("Ring")
        let invalid = points.isEmpty || points.count > 512 || points.contains { !GenUIView.plottable($0.value) }
            || (isPie && (points.contains { $0.value < 0 } || !points.contains { $0.value > 0 }))
        VStack(alignment: .leading, spacing: 6) {
            if let title = options["title"]["text"].string { Text(title).font(.subheadline.bold()) }
            if invalid {
                Label("暂时无法计算图形", systemImage: "info.circle").font(.footnote)
                let keys = Set(rows.flatMap { $0.object.keys }).sorted()
                if keys.count <= 24, rows.count <= 512, keys.count * rows.count <= 1024 {
                    GridTable(columns: keys.map { ["field": .string($0)] }, rows: rows)
                } else {
                    Text("内容超过安全显示限制。").font(.footnote)
                }
            } else {
                Chart(points) { point in
                    if isPie {
                        SectorMark(angle: .value(point.series, point.value), innerRadius: .ratio(kind.contains("Ring") ? 0.5 : 0))
                            .foregroundStyle(by: .value("类别", point.category))
                    } else if kind.contains("Line") || kind.contains("Area") {
                        LineMark(x: .value("类别", point.category), y: .value(point.series, point.value))
                            .foregroundStyle(by: .value("系列", point.series))
                            .symbol(by: .value("系列", point.series))
                    } else {
                        // Bars start at the axis minimum (often not 0, e.g. years).
                        BarMark(x: .value("类别", point.category), yStart: .value("起点", lower == nil ? 0 : domain.lowerBound), yEnd: .value(point.series, point.value))
                            .foregroundStyle(by: .value("系列", point.series))
                            .position(by: .value("系列", point.series))
                    }
                }
                .chartYScale(domain: domain)
                .chartPlotStyle { $0.clipped() }
                .frame(height: 220)
            }
        }
    }
}
