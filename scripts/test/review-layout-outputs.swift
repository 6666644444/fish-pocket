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
        var plots: [JSON] = []
        var counts: [String: Int] = [:]

        func visit(_ value: JSON) {
            if let kind = value["type"].string {
                counts[kind, default: 0] += 1
                if kind == "plot" { plots.append(value); return }
                if let id = value["id"].string {
                    let preferred = value["value"].nonNull
                    switch kind {
                    case "slider", "number":
                        inputs[id] = preferred ?? value["min"]
                        alternatives[id] = [value["min"], value["max"]]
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
            if let source = value["="].string { expressions.append(source) }
            for child in value.array { visit(child) }
            for child in value.object.values { visit(child) }
        }
        visit(root)
        components.merge(counts, uniquingKeysWith: +)
        adjustableInputs += alternatives.count

        func evaluate(_ values: [String: JSON]) -> [ViewFormula.Value?] {
            let scope = ViewFormula.Scope(inputs: values, lets: .null, inlineMath: true)
            var outputs = expressions.map { scope.value(of: $0) }
            for plot in plots {
                guard let low = plot["min"].double, let high = plot["max"].double else { continue }
                for series in plot["series"].array {
                    guard let source = series["y"]["="].string, let tree = ViewFormula.inlineExpression(source) else { continue }
                    for x in [low, (low + high) / 2, high] {
                        outputs.append(scope.ordinate(of: tree, at: x).map(ViewFormula.Value.number))
                    }
                }
            }
            return outputs
        }
        let initial = evaluate(inputs)
        // Plot gaps can be intentional. Only count failed ordinary expressions here.
        initialFormulaErrors += initial.prefix(expressions.count).filter { $0 == nil }.count
        var influences = Array(repeating: 0, count: initial.count)
        for (id, candidates) in alternatives {
            var affected = Set<Int>()
            for value in candidates where value != inputs[id] {
                var changed = inputs
                changed[id] = value
                let outputs = evaluate(changed)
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
