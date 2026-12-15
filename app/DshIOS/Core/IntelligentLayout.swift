import Foundation

/// Versioned assistant presentation. This parser is deliberately separate from tool arguments:
/// a card has no action handler, code interpreter, URL loader or model-provider permissions.
struct IntelligentLayout {
    let fallback: String
    let root: JSON?

    static let language = "firefly-view"
    static let cardLimit = 4
    private static let byteLimit = 12_288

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
              let fallback = json["fallback"].string, !fallback.isEmpty, fallback.utf8.count <= 768 else { return nil }
        var budget = Budget()
        let valid = json["version"].double == 1 && keys(json, ["version", "fallback", "root"]) && budget.node(json["root"], depth: 0) && budget.formulaNames.isSubset(of: budget.inputs)
        return Self(fallback: fallback, root: valid ? json["root"] : nil)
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

    private static func boundedJSON(_ source: String) -> Bool {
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
                if !(0...18).contains(depth) { return false }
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
        return !string.isEmpty && string.utf8.count <= max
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

        mutating func node(_ v: JSON, depth: Int) -> Bool {
            guard depth <= 6, remaining > 0, let type = v["type"].string else { return false }
            remaining -= 1
            func only(_ properties: Set<String>) -> Bool { IntelligentLayout.keys(v, properties.union(["type"])) }
            func optionalText(_ key: String) -> Bool { v[key].isNull || IntelligentLayout.string(v[key]) }
            func tone(_ values: Set<String>) -> Bool { v["tone"].isNull || v["tone"].string.map { values.contains($0) } == true }

            switch type {
            case "stack", "row":
                guard only(type == "stack" && depth == 0 ? ["title", "children"] : ["children"]), optionalText("title"), let children = IntelligentLayout.list(v["children"], 1...(type == "row" ? 4 : 12)) else { return false }
                for child in children where !node(child, depth: depth + 1) { return false }
                return true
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
            guard heavyRemaining > 0, detailRemaining >= count else { return false }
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
            guard Self.identifier(value["id"]), let id = value["id"].string,
                  !["true", "false"].contains(id), inputs.count < 12 else { return false }
            return inputs.insert(id).inserted
        }

        private mutating func display(_ value: JSON) -> Bool {
            IntelligentLayout.string(value) || IntelligentLayout.number(value) != nil || value.bool != nil || formula(value)
        }

        private mutating func formula(_ value: JSON) -> Bool {
            guard IntelligentLayout.keys(value, ["="]), let expression = value["="].string,
                  (1...120).contains(expression.utf8.count) else { return false }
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
            guard let tree = ViewFormula.parse(expression) else { return false }
            return inspect(tree)
        }

        private mutating func inspect(_ node: ViewFormula.Node) -> Bool {
            switch node {
            case .value(.number(let number)): return number.isFinite && abs(number) <= 1e12
            case .value: return true
            case .name(let name): formulaNames.insert(name); return true
            case .unary(_, let child): return inspect(child)
            case .binary(_, let left, let right): return inspect(left) && inspect(right)
            case .choice(let test, let yes, let no): return inspect(test) && inspect(yes) && inspect(no)
            case .call(_, let children): return children.allSatisfy { inspect($0) }
            }
        }
    }
}
