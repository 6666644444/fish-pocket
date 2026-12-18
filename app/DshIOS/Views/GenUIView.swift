import Charts
import SwiftUI

/// Native rendering of the ```schemaJson blocks dsh-genui teaches the model
/// to write: an OpenTiny low-code tree (Page → TinyCard → Text / TinyGrid /
/// TinyHuicharts*). Interactive parts (state, methods, events) stay in the web
/// version; components this renderer does not know show their children.
struct GenUIView: View {
    let node: JSON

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
        case _ where LegacyLayout.isChart(name):
            if let plan = LegacyLayout.chartPlan(kind: name, props: props) {
                ChartView(kind: name, options: props["options"].isNull ? props : props["options"], plan: plan)
            }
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

    private func cell(_ value: JSON) -> String { LegacyLayout.gridCellText(value) }
}

/// HuiCharts options (`data` rows, `xAxis.data` naming the category field) as Swift Charts.
private struct ChartView: View {
    let kind: String
    let options: JSON
    let plan: LegacyLayout.ChartPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = options["title"]["text"].string { Text(title).font(.subheadline.bold()) }
            switch plan {
            case .table(let keys, let rows):
                Label("暂时无法计算图形", systemImage: "info.circle").font(.footnote)
                GridTable(columns: keys.map { ["field": .string($0)] }, rows: rows)
            case .plot(let points):
                let lower = options["yAxis"]["min"].double
                let upper = options["yAxis"]["max"].double
                let domain = LegacyLayout.chartYDomain(lower: lower, upper: upper, values: points.map(\.value), kind: kind)
                let pie = LegacyLayout.isPie(kind)
                let line = LegacyLayout.isLine(kind)
                Chart(points) { point in
                    if pie {
                        SectorMark(angle: .value(point.series, point.value), innerRadius: .ratio(kind.contains("Ring") ? 0.5 : 0))
                            .foregroundStyle(by: .value("类别", point.category))
                    } else if line {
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
