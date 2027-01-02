import Foundation

/// Versioned assistant presentation. This parser is deliberately separate from tool arguments:
/// a card has no action handler, code interpreter, URL loader or model-provider permissions.
struct IntelligentLayout {
    /// A small user-safe diagnosis. Never echo the rejected expression or raw JSON.
    enum Rejection: String {
        case version, component, formula, budget, incomplete, malformed, interrupted
    }

    enum Presentation: Equatable {
        case pending
        case ready(root: JSON, summary: String)
        case fallback(summary: String?, reason: Rejection)
    }

    /// Keep the partial JSON private and inert. A closing delimiter at the stream
    /// tail can still be extended into a malformed one by the very next character.
    static func presentation(_ source: String, closed: Bool, endsAtEOF: Bool, ordinal: Int,
                             streaming: Bool) -> Presentation {
        // Position identifies a fence. It must never disqualify a later valid card.
        guard ordinal >= 0 else { return .fallback(summary: nil, reason: .malformed) }
        if streaming && endsAtEOF { return .pending }
        guard source.utf8.count <= byteLimit else { return .fallback(summary: nil, reason: .budget) }
        let card = cachedDecode(source)
        guard closed else { return .fallback(summary: card?.fallback, reason: .incomplete) }
        guard let card else { return .fallback(summary: nil, reason: .malformed) }
        guard let root = card.root else { return .fallback(summary: card.fallback, reason: card.rejection ?? .component) }
        return .ready(root: root, summary: card.fallback)
    }
    let fallback: String
    let root: JSON?
    let rejection: Rejection?

    static let language = "firefly-view"
    static let plotSamples = 81
    /// Shared with the text renderer so a rejected oversized card can explain that it
    /// was bounded without exposing its JSON.
    static let byteLimit = 12_288

    private final class CacheEntry: NSObject {
        let value: IntelligentLayout?
        init(_ value: IntelligentLayout?) { self.value = value }
    }

    private static let cache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = 64
        cache.totalCostLimit = 256 * 1024
        return cache
    }()

    /// A complete fence is immutable while following prose streams in; do not revalidate it
    /// on every text fragment or on every history row mount.
    static func cachedDecode(_ source: String) -> Self? {
        let cost = source.utf8.count
        guard cost <= byteLimit else { return nil }
        let key = source as NSString
        if let entry = cache.object(forKey: key) { return entry.value }
        let value = decode(source)
        cache.setObject(CacheEntry(value), forKey: key, cost: cost)
        return value
    }

    static func decode(_ source: String) -> Self? {
        guard source.utf8.count <= byteLimit, boundedJSON(source),
              let json = try? JSONDecoder().decode(JSON.self, from: Data(source.utf8)),
              let fallback = json["fallback"].string, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, fallback.utf8.count <= 768 else { return nil }
        var budget = Budget()
        let rejection: Rejection?
        if json["version"].double != 1 {
            rejection = .version
        } else if !keys(json, ["version", "fallback", "root"]) || !budget.node(json["root"], depth: 0) {
            rejection = budget.rejection
        } else if !budget.formulaNames.isSubset(of: budget.inputs) || (budget.hasPlot && budget.inputs.contains("x")) {
            rejection = .formula
        } else {
            rejection = nil
        }
        return Self(fallback: fallback, root: rejection == nil ? json["root"] : nil, rejection: rejection)
    }

    /// Round-trip numeric data rather than Apple's default six-digit formatting.
    static func spreadsheetNumber(_ value: Double) -> String {
        if let integer = Int64(exactly: value) { return String(integer) }
        return String(value)
    }

    /// Clipboard labels stay single-line literal fields when pasted into spreadsheets.
    /// The separately rendered numeric values are not sent through this label encoder.
    static func spreadsheetLabel(_ input: String) -> String {
        let clean = input.map { $0.isNewline || $0 == "\t" ? " " : String($0) }.joined()
        let first = clean.unicodeScalars.first { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
        }
        if let first, "=+-@".unicodeScalars.contains(first) { return "'" + clean }
        return clean
    }

    static func boundedJSON(_ source: String, maximumDepth: Int = 18) -> Bool {
        var depth = 0
        var quoted = false
        var escaped = false
        for byte in source.utf8 {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else {
                switch byte {
                case 34: quoted = true
                case 123, 91: depth += 1
                case 125, 93: depth -= 1
                default: break
                }
                if depth < 0 || depth > maximumDepth { return false }
            }
        }
        return depth == 0 && !quoted
    }

    private static func keys(_ node: JSON, _ allowed: Set<String>) -> Bool {
        if case .object(let value) = node { return value.keys.allSatisfy { allowed.contains($0) } }
        return false
    }

    private static func list(_ value: JSON, _ count: ClosedRange<Int>) -> [JSON]? {
        guard case .array(let list) = value, count.contains(list.count) else { return nil }
        return list
    }

    private static func string(_ value: JSON, max: Int = 256) -> Bool {
        guard let string = value.string else { return false }
        return string.utf8.count <= max && !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func number(_ value: JSON) -> Double? {
        guard let x = value.double, x.isFinite, abs(x) <= 1e12 else { return nil }
        return x
    }

    private struct Budget {
        var remaining = 32
        var detailRemaining = 256
        var heavyRemaining = 6
        var inputs = Set<String>()
        var formulaNames = Set<String>()
        var hasPlot = false
        var rejection = Rejection.component

        mutating func node(_ v: JSON, depth: Int) -> Bool {
            guard depth <= 6, remaining > 0 else { rejection = .budget; return false }
            guard let type = v["type"].string else { return false }
            remaining -= 1
            func only(_ properties: Set<String>) -> Bool { IntelligentLayout.keys(v, properties.union(["type"])) }
            func optionalText(_ key: String) -> Bool { v[key].isNull || IntelligentLayout.string(v[key]) }
            func tone(_ values: Set<String>) -> Bool { v["tone"].isNull || v["tone"].string.map { values.contains($0) } == true }

            switch type {
            case "stack", "row":
                guard only(type == "stack" && depth == 0 ? ["title", "children"] : ["children"]), optionalText("title"), let children = IntelligentLayout.list(v["children"], 1...(type == "row" ? 4 : 12)) else { return false }
                for child in children where !node(child, depth: depth + 1) { return false }
                return true
            case "timeline":
                guard only(["items"]), let items = IntelligentLayout.list(v["items"], 1...12),
                      spendDetails(items.count) else { return false }
                return items.allSatisfy { item in
                    IntelligentLayout.keys(item, ["label", "title", "detail"])
                        && IntelligentLayout.string(item["title"], max: 128)
                        && (item["label"].isNull || IntelligentLayout.string(item["label"], max: 64))
                        && (item["detail"].isNull || IntelligentLayout.string(item["detail"], max: 384))
                }
            case "details":
                guard only(["id", "title", "children", "value"]),
                      IntelligentLayout.string(v["title"], max: 128),
                      v["value"].isNull || v["value"].bool != nil, input(v),
                      let children = IntelligentLayout.list(v["children"], 1...12) else { return false }
                for child in children where !node(child, depth: depth + 1) { return false }
                return true
            case "tabs":
                guard only(["id", "options", "value"]), input(v),
                      let options = IntelligentLayout.list(v["options"], 2...4) else { return false }
                var values = Set<JSON>()
                for option in options {
                    guard IntelligentLayout.keys(option, ["label", "value", "children"]),
                          IntelligentLayout.string(option["label"], max: 64),
                          Self.identifier(option["value"]), values.insert(option["value"]).inserted,
                          let children = IntelligentLayout.list(option["children"], 1...12) else { return false }
                    // Inspect even invisible panes. Hiding a control must not hide its cost or permissions.
                    for child in children where !node(child, depth: depth + 1) { return false }
                }
                return v["value"].isNull || values.contains(v["value"])
            case "text", "callout":
                return only(["text", "tone"]) && display(v["text"]) && tone(["muted", "good", "warn", "bad"])
            case "metric":
                return only(["label", "value", "caption", "tone"]) && display(v["label"]) && display(v["value"])
                    && (v["caption"].isNull || display(v["caption"])) && tone(["good", "warn", "bad"])
            case "progress":
                // Keep the percentage conversion in the shared UI within its normal domain.
                guard only(["label", "percent", "valueLabel", "tone"]), let x = IntelligentLayout.number(v["percent"]), (0...100).contains(x) else { return false }
                return (v["label"].isNull || display(v["label"]))
                    && (v["valueLabel"].isNull || display(v["valueLabel"]))
                    && tone(["good", "warn", "bad"])
            case "table":
                guard only(["columns", "rows"]),
                      let columns = IntelligentLayout.list(v["columns"], 1...6),
                      let rows = IntelligentLayout.list(v["rows"], 1...12),
                      columns.allSatisfy({ IntelligentLayout.keys($0, ["label"]) && IntelligentLayout.string($0["label"], max: 64) }),
                      spendDetails((rows.count + 1) * columns.count) else { return false }
                for row in rows {
                    guard let cells = IntelligentLayout.list(row, columns.count...columns.count),
                          cells.allSatisfy({ display($0) }) else { return false }
                }
                return true
            case "chart":
                guard only(["kind", "title", "categories", "series"]), optionalText("title"),
                      let kind = v["kind"].string, ["bar", "line", "area", "hbar", "donut"].contains(kind),
                      let categories = IntelligentLayout.list(v["categories"], 1...20),
                      categories.allSatisfy({ IntelligentLayout.string($0, max: 64) }),
                      Set(categories).count == categories.count,
                      let series = IntelligentLayout.list(v["series"], 1...(kind == "donut" ? 1 : 4)),
                      Set(series.map { $0["name"] }).count == series.count,
                      spendDetails(categories.count * series.count) else { return false }
                return series.allSatisfy {
                    guard IntelligentLayout.keys($0, ["name", "values"]), IntelligentLayout.string($0["name"], max: 64),
                          let values = IntelligentLayout.list($0["values"], categories.count...categories.count) else { return false }
                    if kind != "donut" {
                        return values.allSatisfy { IntelligentLayout.number($0) != nil || formula($0) }
                    }
                    let numbers = values.compactMap(IntelligentLayout.number)
                    return numbers.count == values.count && numbers.allSatisfy { $0 >= 0 } && numbers.contains { $0 > 0 }
                }
            case "plot":
                guard only(["title", "min", "max", "xLabel", "yLabel", "series"]), optionalText("title"),
                      v["xLabel"].isNull || IntelligentLayout.string(v["xLabel"], max: 64),
                      v["yLabel"].isNull || IntelligentLayout.string(v["yLabel"], max: 64),
                      let low = IntelligentLayout.number(v["min"]), let high = IntelligentLayout.number(v["max"]),
                      high - low >= 0.000_001,
                      let series = IntelligentLayout.list(v["series"], 1...2),
                      Set(series.map { $0["name"] }).count == series.count,
                      spendDetails(IntelligentLayout.plotSamples * series.count) else { return false }
                let step = (high - low) / Double(IntelligentLayout.plotSamples - 1)
                // Adjacent points must be distinguishable even near the ends of a large domain.
                guard step >= max(low.ulp, high.ulp) else { return false }
                hasPlot = true
                for item in series {
                    guard IntelligentLayout.keys(item, ["name", "y"]),
                          IntelligentLayout.string(item["name"], max: 64),
                          formula(item["y"], localX: true) else { return false }
                }
                return true
            case "number", "slider":
                guard only(["id", "label", "min", "max", "step", "value", "unit"]),
                      let lo = IntelligentLayout.number(v["min"]), let hi = IntelligentLayout.number(v["max"]), lo < hi,
                      let step = IntelligentLayout.number(v["step"]), step >= 0.000_001, step <= hi - lo,
                      (hi - lo) / step <= 100_000, lo + step > lo, hi - step < hi else { return false }
                if !v["value"].isNull {
                    guard let value = IntelligentLayout.number(v["value"]), (lo...hi).contains(value) else { return false }
                }
                return optionalText("unit") && IntelligentLayout.string(v["label"], max: 96) && input(v)
            case "toggle":
                return only(["id", "label", "value"]) && IntelligentLayout.string(v["label"], max: 96)
                    && (v["value"].isNull || v["value"].bool != nil) && input(v)
            case "diagram":
                guard only(["summary", "shapes", "animate"]),
                      IntelligentLayout.string(v["summary"], max: 384),
                      v["animate"].isNull || v["animate"].bool != nil,
                      let shapes = IntelligentLayout.list(v["shapes"], 1...48), spendDetails(shapes.count) else { return false }
                return shapes.allSatisfy(Self.shape)
            case "choice":
                guard only(["id", "label", "options", "value"]), IntelligentLayout.string(v["label"], max: 96),
                      let options = IntelligentLayout.list(v["options"], 2...8),
                      options.allSatisfy({ IntelligentLayout.keys($0, ["label", "value"]) &&
                          IntelligentLayout.string($0["label"], max: 96) && Self.identifier($0["value"]) }) else { return false }
                let values = Set(options.map { $0["value"] })
                return values.count == options.count && (v["value"].isNull || values.contains(v["value"])) && input(v)
            default: return false
            }
        }

        private mutating func spendDetails(_ count: Int) -> Bool {
            guard heavyRemaining > 0, detailRemaining >= count else { rejection = .budget; return false }
            heavyRemaining -= 1
            detailRemaining -= count
            return true
        }

        private static func shape(_ shape: JSON) -> Bool {
            guard let kind = shape["kind"].string else { return false }
            let coordinates: Set<String>
            switch kind {
            case "line": coordinates = ["x", "y", "x2", "y2"]
            case "rect": coordinates = ["x", "y", "width", "height"]
            case "circle": coordinates = ["x", "y", "radius"]
            default: return false
            }
            guard IntelligentLayout.keys(shape, coordinates.union(["kind", "tone"])),
                  shape["tone"].isNull || shape["tone"].string.map({ ["accent", "ink", "muted", "good", "warn", "bad"].contains($0) }) == true else { return false }
            return coordinates.allSatisfy { key in
                guard let x = IntelligentLayout.number(shape[key]), (0...1).contains(x) else { return false }
                return !["width", "height", "radius"].contains(key) || x > 0
            }
        }

        private static func identifier(_ value: JSON) -> Bool {
            guard let name = value.string, (1...32).contains(name.utf8.count),
                  let first = name.first, first.isASCII, first.isLetter || first == "_" else { return false }
            return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        }

        private mutating func input(_ value: JSON) -> Bool {
            guard inputs.count < 12 else { rejection = .budget; return false }
            guard Self.identifier(value["id"]), let id = value["id"].string,
                  !["true", "false"].contains(id) else { return false }
            return inputs.insert(id).inserted
        }

        private mutating func display(_ value: JSON) -> Bool {
            IntelligentLayout.string(value) || IntelligentLayout.number(value) != nil || value.bool != nil || formula(value)
        }

        private mutating func formula(_ value: JSON, localX: Bool = false) -> Bool {
            guard IntelligentLayout.keys(value, ["="]), let expression = value["="].string else { return false }
            guard expression.utf8.count <= 120 else { rejection = .budget; return false }
            rejection = .formula
            // Choice values are short identifiers. Allow those as single-quoted literals,
            // not arbitrary quoted prose, escaped text, or let assignments.
            let parts = expression.split(separator: "'", omittingEmptySubsequences: false)
            guard !parts.count.isMultiple(of: 2) else { return false }
            for (index, part) in parts.enumerated() {
                if index.isMultiple(of: 2) {
                    guard part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_ .+-*/%<>=!&|?:(),".contains($0)) }) else { return false }
                } else {
                    guard Self.identifier(.string(String(part))) else { return false }
                }
            }
            guard let tree = ViewFormula.inlineExpression(expression), inspect(tree, localX: localX) else { return false }
            rejection = .component
            return true
        }

        private mutating func inspect(_ node: ViewFormula.Node, localX: Bool) -> Bool {
            switch node {
            case .value(.number(let number)): return number.isFinite && abs(number) <= 1e12
            case .value: return true
            case .name(let name):
                if !localX || name != "x" { formulaNames.insert(name) }
                return true
            case .unary(_, let child): return inspect(child, localX: localX)
            case .binary(_, let left, let right): return inspect(left, localX: localX) && inspect(right, localX: localX)
            case .choice(let test, let yes, let no):
                return inspect(test, localX: localX) && inspect(yes, localX: localX) && inspect(no, localX: localX)
            case .call(_, let children): return children.allSatisfy { inspect($0, localX: localX) }
            }
        }
    }
}
