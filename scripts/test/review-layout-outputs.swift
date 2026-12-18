// Offline, aggregate-only adapter for the production Markdown and card decoders.
// One complete assistant Markdown string per record. No WebKit or SwiftUI here.
import Foundation

private struct Capture: Decodable {
    let answer: String
    let completed: Bool
}

private struct Review: Encodable {
    var markdown: [String: Int] = [:]
    var components: [String: Int] = [:]
    var rejections: [String: Int] = [:]
    var ready = 0
    var adjustableInputs = 0
    var inputsChangingAFormula = 0
    var mostInputsChangingOneResult = 0
    var initialFormulaErrors = 0
    var emptyPlotSeries = 0

    init(_ capture: Capture) {
        for block in MarkdownBlock.parse(capture.answer) {
            switch block {
            case .heading: markdown["heading", default: 0] += 1
            case .paragraph: markdown["paragraph", default: 0] += 1
            case .list: markdown["list", default: 0] += 1
            case .quote: markdown["quote", default: 0] += 1
            case .code: markdown["code", default: 0] += 1
            case .table: markdown["table", default: 0] += 1
            case .rule: markdown["rule", default: 0] += 1
            case .math: markdown["math", default: 0] += 1
            case .image: markdown["image", default: 0] += 1
            case let .intelligentLayout(body, closed, atEnd, ordinal):
                markdown["layout", default: 0] += 1
                guard capture.completed else {
                    rejections["interrupted", default: 0] += 1
                    continue
                }
                switch IntelligentLayout.presentation(body, closed: closed, endsAtEOF: atEnd,
                                                       ordinal: ordinal, streaming: false) {
                case .ready(let root, _):
                    ready += 1
                    inspect(root)
                case .fallback(_, let reason): rejections[reason.rawValue, default: 0] += 1
                case .pending: rejections["pending", default: 0] += 1
                }
            }
        }
    }

    // Probe only validated trees. Sample one control at a time with all others at
    // their defaults. This includes hidden panes, excludes navigation controls as
    // calculator inputs, and cannot establish visibility or mathematical correctness.
    private mutating func inspect(_ root: JSON) {
        var inputs: [String: JSON] = [:]
        var alternatives: [String: [JSON]] = [:]
        var expressions: [String] = []
        var chartValues: [String] = []
        var annotations: [String] = []
        var plots: [JSON] = []
        var counts: [String: Int] = [:]

        func visit(_ value: JSON) {
            if let kind = value["type"].string {
                counts[kind, default: 0] += 1
                // An updated label or caption alone does not update a calculator's
                // result. Keep those formulas in the initial-error diagnostics.
                switch kind {
                case "plot": plots.append(value)
                case "chart":
                    for series in value["series"].array {
                        chartValues += series["values"].array.compactMap { $0["="].string }
                    }
                case "metric":
                    if let source = value["value"]["="].string { expressions.append(source) }
                    annotations += ["label", "caption"].compactMap { value[$0]["="].string }
                case "progress":
                    annotations += ["label", "valueLabel"].compactMap { value[$0]["="].string }
                case "text", "callout":
                    if let source = value["text"]["="].string { expressions.append(source) }
                case "table":
                    for row in value["rows"].array {
                        expressions += row.array.compactMap { $0["="].string }
                    }
                default: break
                }
                if let id = value["id"].string {
                    let preferred = value["value"].nonNull
                    switch kind {
                    case "slider", "number":
                        inputs[id] = preferred ?? value["min"]
                        if let low = value["min"].double, let high = value["max"].double,
                           let step = value["step"].double {
                            // Include interior steps. Endpoints alone miss conditional
                            // results, and a raw maximum can lie off the control's grid.
                            let span = (high - low) / step
                            let probes: [Double] = [0, 1, span / 2, span.rounded(.down), span]
                            alternatives[id] = Array(Set(probes.map { JSON.number(min(high, low + $0.rounded() * step)) }))
                        }
                    case "toggle", "details":
                        inputs[id] = preferred ?? .bool(false)
                        if kind == "toggle" { alternatives[id] = [.bool(false), .bool(true)] }
                    case "choice", "tabs":
                        inputs[id] = preferred ?? value["options"][0]["value"]
                        if kind == "choice" { alternatives[id] = value["options"].array.map { $0["value"] } }
                    default: break
                    }
                }
            }
            for child in value["children"].array { visit(child) }
            for option in value["options"].array {
                for child in option["children"].array { visit(child) }
            }
        }
        visit(root)
        components.merge(counts, uniquingKeysWith: +)
        adjustableInputs += alternatives.count

        func evaluate(_ values: [String: JSON]) -> (outputs: [ViewFormula.Value?], emptySeries: Int) {
            let scope = ViewFormula.Scope(inputs: values, lets: .null, inlineMath: true)
            var outputs = expressions.map { scope.value(of: $0) }
            // Mirror BotViewBody.points: formatted text, flags and oversized
            // numbers are not chart marks. The UI falls back to a table.
            for source in chartValues {
                if case .number(let value)? = scope.value(of: source), value.isFinite, abs(value) <= 1e12 {
                    outputs.append(.number(value))
                } else {
                    outputs.append(nil)
                }
            }
            var empty = 0
            for plot in plots {
                let data = IntelligentLayoutPlotData(node: plot, scope: scope)
                for series in plot["series"].array {
                    // Align by series and sample index, including gaps. Segment
                    // numbers and the compacted sample array vary with inputs.
                    var slots = [ViewFormula.Value?](repeating: nil, count: IntelligentLayout.plotSamples)
                    let name = series["name"].string ?? ""
                    for point in data.samples where point.series == name {
                        slots[point.index] = .number(point.y)
                    }
                    if slots.allSatisfy({ $0 == nil }) { empty += 1 }
                    outputs += slots
                }
            }
            return (outputs, empty)
        }
        let (initial, empty) = evaluate(inputs)
        emptyPlotSeries += empty
        // Partial plot gaps can be intentional. Keep them out of formula errors.
        initialFormulaErrors += initial.prefix(expressions.count + chartValues.count).filter { $0 == nil }.count
        let defaults = ViewFormula.Scope(inputs: inputs, lets: .null, inlineMath: true)
        initialFormulaErrors += annotations.filter { defaults.value(of: $0) == nil }.count
        var influences = Array(repeating: 0, count: initial.count)
        for (id, candidates) in alternatives {
            var affected = Set<Int>()
            for value in candidates where value != inputs[id] {
                var changed = inputs
                changed[id] = value
                let outputs = evaluate(changed).outputs
                for index in initial.indices {
                    guard let before = initial[index], let after = outputs[index] else { continue }
                    if before != after { affected.insert(index) }
                }
            }
            if !affected.isEmpty { inputsChangingAFormula += 1 }
            for index in affected { influences[index] += 1 }
        }
        // Three unrelated one-slider cards do not make a three-input calculator.
        mostInputsChangingOneResult = max(mostInputsChangingOneResult, influences.max() ?? 0)
    }
}

@main
private enum LayoutOutputReview {
    static func main() throws {
        let encoder = JSONEncoder()
        while let line = readLine() {
            let item = try JSON.parse(Data(line.utf8)).decode(Capture.self)
            let report = try encoder.encode(Review(item))
            print(String(decoding: report, as: UTF8.self))
        }
    }
}
