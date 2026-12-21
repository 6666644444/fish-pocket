import Foundation

/// A small numeric subset for read-only previews. Never present a stale XLSX
/// calculation cache as a value. Unsupported expressions remain visible as formulas.
struct OfficeSheet: Sendable, Identifiable {
    struct Address: Hashable, Sendable {
        let row: Int
        let column: Int

        init(_ row: Int, _ column: Int) { self.row = row; self.column = column }

        init?(_ text: String) {
            guard text.utf8.count <= 12 else { return nil }
            var letters = 0, digits = 0, col = 0, r = 0
            for b in text.uppercased().utf8 {
                if (65...90).contains(b), digits == 0, letters < 3 {
                    col = col * 26 + Int(b) - 64
                    letters += 1
                } else if (48...57).contains(b), letters > 0 {
                    r = r * 10 + Int(b) - 48
                    digits += 1
                } else { return nil }
            }
            guard (1...1048576).contains(r), (1...16384).contains(col) else { return nil }
            row = r
            column = col
        }

        static func label(_ column: Int) -> String {
            var n = column, name = ""
            while n > 0 {
                n -= 1
                name = String(UnicodeScalar(65 + n % 26)!) + name
                n /= 26
            }
            return name
        }
    }

    let id: String
    let name: String
    let rows: [Int]
    let columns: [Int]
    let values: [Address: String]
    let formulas: [Address: String]
    let truncated: Bool

    // Only the anchor of an array or data table has <f>. The other <v>
    // entries are calculation caches too, even when the anchor is hidden.
    private static func calculatedRanges(in table: OfficeElement, budget: inout Int) throws -> Set<Address> {
        var covered = Set<Address>()
        for row in table.children where row.name == "row" {
            try Task.checkCancellation()
            for cell in row.children where cell.name == "c" {
                guard let formula = cell.child("f"),
                      let kind = formula.attr["t"], kind == "array" || kind == "dataTable" else { continue }
                // A non-anchor may repeat the formula type without its own range.
                let bounds = formula.attr["ref"] ?? cell.attr["r"] ?? ""
                let range = bounds.split(separator: ":", omittingEmptySubsequences: false)
                guard (1...2).contains(range.count), let first = Address(String(range[0])),
                      let last = Address(String(range[range.count - 1])),
                      first.row <= last.row, first.column <= last.column else { throw OfficePackage.Failure.invalid }
                let count = (last.row - first.row + 1) * (last.column - first.column + 1)
                guard count <= budget else { throw OfficePackage.Failure.limit }
                budget -= count
                for r in first.row...last.row {
                    for c in first.column...last.column { covered.insert(Address(r, c)) }
                }
            }
        }
        return covered
    }

    static func read(_ book: OfficePackage) throws -> [Self] {
        let path = "xl/workbook.xml"
        let sheets = try book.xml(path).child("sheets")?.children ?? []
        let targets = try book.relationships(for: path, type: "worksheet")
        func plain(_ node: OfficeElement) -> String {
            node.children.compactMap { run -> String? in
                if run.name == "t" { return run.text }
                return run.name == "r" ? run.child("t")?.text : nil
            }.joined()
        }
        var shared: [String] = []
        if book.contains("xl/sharedStrings.xml") {
            shared = try book.xml("xl/sharedStrings.xml").children.filter { $0.name == "si" }.map(plain)
        }
        var output: [Self] = []
        var budget = 20000, calculatedBudget = 20000, textBudget = 4 * 1024 * 1024
        for sheet in sheets where sheet.name == "sheet" && (sheet.attr["state"] ?? "visible") == "visible" {
            try Task.checkCancellation()
            guard let key = sheet.attr["r:id"], let target = targets[key], target.hasPrefix("xl/worksheets/"),
                  let name = sheet.attr["name"], name.utf8.count < 512, !output.contains(where: { $0.id == target })
            else { throw OfficePackage.Failure.invalid }
            guard output.count < 32 else { throw OfficePackage.Failure.limit }
            let root = try book.xml(target)
            guard let table = root.child("sheetData") else { throw OfficePackage.Failure.invalid }
            let hidden: (OfficeElement) -> Bool = { ["1", "true"].contains($0.attr["hidden"] ?? "") }
            var hiddenColumns = IndexSet()
            for col in root.child("cols")?.children ?? [] where hidden(col) {
                guard let lo = Int(col.attr["min"] ?? ""), let hi = Int(col.attr["max"] ?? ""),
                      lo >= 1, hi >= lo, hi <= 16384 else { throw OfficePackage.Failure.limit }
                hiddenColumns.insert(integersIn: lo...hi)
            }
            var cells: [Address: String] = [:], formulas: [Address: String] = [:]
            var numbers: [Address: Double] = [:]
            var skipped = false
            let calculated = try calculatedRanges(in: table, budget: &calculatedBudget)
            var omitted = calculated
            var seenRows = Set<Int>()
            var rowNumber = 0
            var rowIDs = Set<Int>(), columnIDs = Set<Int>()
            for row in table.children where row.name == "row" {
                try Task.checkCancellation()
                let rowHidden = hidden(row)
                if let label = row.attr["r"] {
                    guard let n = Int(label) else { throw OfficePackage.Failure.invalid }
                    rowNumber = n
                } else if let first = row.child("c")?.attr["r"], let address = Address(first) {
                    rowNumber = address.row
                } else { rowNumber += 1 }
                guard (1...1048576).contains(rowNumber), seenRows.insert(rowNumber).inserted else {
                    throw OfficePackage.Failure.invalid
                }
                var column = 0
                for cell in row.children where cell.name == "c" {
                    let ref: Address
                    if let label = cell.attr["r"] {
                        guard let location = Address(label) else { throw OfficePackage.Failure.invalid }
                        ref = location
                    } else { ref = Address(rowNumber, column + 1) }
                    column = ref.column
                    guard ref.row == rowNumber, column <= 16384, cells[ref] == nil else { throw OfficePackage.Failure.invalid }
                    let v = cell.child("v")?.text ?? ""
                    let kind = cell.attr["t"] ?? "n"
                    let formula = cell.child("f")
                    // Formatting alone creates cells in ordinary spreadsheets.
                    if kind == "n", v.isEmpty, formula == nil, !calculated.contains(ref) { continue }
                    if rowHidden || hiddenColumns.contains(ref.column) { omitted.insert(ref); continue }
                    guard budget > 0, rowIDs.count < 300 || rowIDs.contains(ref.row),
                          columnIDs.count < 52 || columnIDs.contains(ref.column) else {
                        omitted.insert(ref); skipped = true; continue
                    }
                    rowIDs.insert(ref.row)
                    columnIDs.insert(ref.column)
                    budget -= 1
                    if calculated.contains(ref) || formula != nil {
                        let body = formula?.text ?? ""
                        if calculated.contains(ref) { skipped = true }
                        else { formulas[ref] = body }
                        cells[ref] = body.isEmpty ? "ƒx —" : "=" + String(body.prefix(512))
                    } else if kind == "s" {
                        guard let n = Int(v), shared.indices.contains(n) else { throw OfficePackage.Failure.invalid }
                        cells[ref] = shared[n]
                    } else if kind == "inlineStr" {
                        cells[ref] = cell.child("is").map(plain) ?? ""
                    } else if kind == "b" {
                        switch v {
                        case "1", "true": cells[ref] = "TRUE"
                        case "0", "false": cells[ref] = "FALSE"
                        default: cells[ref] = "—"
                        }
                    } else {
                        cells[ref] = v
                        if kind == "n", let value = Double(v), value.isFinite { numbers[ref] = value }
                    }
                    if let text = cells[ref] {
                        guard text.utf8.count <= textBudget else { throw OfficePackage.Failure.limit }
                        textBudget -= text.utf8.count
                        if text.utf8.count > 4096 {
                            cells[ref] = String(text.prefix(1024)) + "…"
                            skipped = true
                        }
                    }
                }
            }
            if !formulas.isEmpty {
                var evaluator = OfficeArithmetic(values: numbers, formulas: formulas, occupied: Set(cells.keys).union(omitted))
                for ref in formulas.keys.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
                    try Task.checkCancellation()
                    if let value = evaluator.number(ref) {
                        let literal = String(format: "%.15g", value)
                        cells[ref] = literal.hasSuffix(".0") ? String(literal.dropLast(2)) : literal
                    }
                }
            }
            output.append(Self(id: target, name: name, rows: rowIDs.sorted(), columns: columnIDs.sorted(),
                               values: cells, formulas: formulas, truncated: skipped))
        }
        guard !output.isEmpty else { throw OfficePackage.Failure.invalid }
        return output
    }
}

struct OfficeArithmetic {
    typealias Address = OfficeSheet.Address
    var values: [Address: Double]
    let formulas: [Address: String]
    let occupied: Set<Address>
    var active = Set<Address>()
    var remaining = 100000
    // This evaluator lives only for one immutable worksheet. Cache successful
    // aggregates, never cycles or partially evaluated ranges.
    var aggregates: [String: Double] = [:]

    mutating func number(_ ref: Address) -> Double? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        if let value = values[ref] { return value }
        guard let expression = formulas[ref], expression.utf8.count <= 256, active.count < 32,
              active.insert(ref).inserted else { return nil }
        defer { active.remove(ref) }
        guard let value = calculate(expression.uppercased()), value.isFinite else { return nil }
        values[ref] = value
        return value
    }

    private func address(_ raw: String) -> Address? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.range(of: #"^\$?[A-Z]{1,3}\$?[1-9][0-9]{0,6}$"#, options: .regularExpression) != nil else { return nil }
        return Address(s.replacingOccurrences(of: "$", with: ""))
    }

    private mutating func scalar(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if let n = Double(s), n.isFinite, !s.contains("X") { return n }
        guard let ref = address(s) else { return nil }
        return number(ref)
    }

    private mutating func calculate(_ formula: String) -> Double? {
        if let start = formula.firstIndex(of: "("), formula.last == ")" {
            let function = String(formula[..<start])
            guard ["SUM","AVERAGE","MIN","MAX","COUNT"].contains(function) else { return nil }
            let pair = formula[formula.index(after: start)..<formula.index(before: formula.endIndex)]
                .split(separator: ":", omittingEmptySubsequences: false)
            guard pair.count == 2, let a = address(String(pair[0])), let b = address(String(pair[1])),
                  a.row <= b.row, a.column <= b.column,
                  (b.row-a.row+1)*(b.column-a.column+1) <= 10000 else { return nil }
            if let cached = aggregates[formula] { return cached }
            var list: [Double] = []
            for row in a.row...b.row {
                for column in a.column...b.column {
                    guard remaining > 0 else { return nil }
                    remaining -= 1
                    let key = Address(row, column)
                    if !occupied.contains(key) { continue }
                    guard let n = number(key) else { return nil }
                    list.append(n)
                }
            }
            let result: Double?
            switch function {
            case "SUM": result = list.reduce(0, +)
            case "COUNT": result = Double(list.count)
            case "AVERAGE": result = list.isEmpty ? nil : list.reduce(0, +) / Double(list.count)
            case "MIN": result = list.min()
            default: result = list.max()
            }
            if let result, result.isFinite { aggregates[formula] = result }
            return result
        }
        if let literal = Double(formula), literal.isFinite, !formula.contains("X") { return literal }
        let operators = formula.indices.filter { "+-*/".contains(formula[$0]) }
        if operators.isEmpty { return scalar(formula) }
        guard operators.count == 1, let i = operators.first,
              let lhs = scalar(String(formula[..<i])),
              let rhs = scalar(String(formula[formula.index(after: i)...])) else { return nil }
        switch formula[i] {
        case "+": return lhs + rhs
        case "-": return lhs - rhs
        case "*": return lhs * rhs
        default: return rhs == 0 ? nil : lhs / rhs
        }
    }
}
