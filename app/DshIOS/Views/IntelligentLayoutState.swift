import Combine
import CryptoKit
import Foundation

/// Per-card state, deliberately outside model context, tool results and Bot form replies.
/// This type only receives roots accepted by IntelligentLayout.decode.
@MainActor
final class IntelligentLayoutState: ObservableObject {
    /// The timeline slot outlives its chart and controls while scrolling. Retain
    /// only edited positions so eviction from the 64-record disk history cannot
    /// reset a card in a still-open conversation.
    final class Slot {
        fileprivate var record: Record?
    }

    fileprivate struct Record: Codable {
        let key: String
        let positions: [Double]
    }

    private struct Control {
        let id: String
        let node: JSON

        var initial: JSON {
            if !node["value"].isNull { return node["value"] }
            switch node["type"].string {
            case "toggle", "details": return .bool(false)
            case "choice", "tabs": return node["options"][0]["value"]
            default: return node["min"]
            }
        }

        // Never persist labels, option values, input names, user text or form data.
        func position(_ value: JSON) -> Double? {
            switch node["type"].string {
            case "toggle", "details": return value.bool.map { $0 ? 1 : 0 }
            case "choice", "tabs": return node["options"].array.firstIndex { $0["value"] == value }.map { Double($0) }
            default:
                guard let number = value.double, number.isFinite,
                      let low = node["min"].double, let high = node["max"].double,
                      low <= number, number <= high else { return nil }
                return number
            }
        }

        func value(at position: Double) -> JSON? {
            guard position.isFinite else { return nil }
            switch node["type"].string {
            case "toggle", "details": return position == 0 || position == 1 ? .bool(position == 1) : nil
            case "choice", "tabs":
                guard let index = Int(exactly: position), node["options"].array.indices.contains(index) else { return nil }
                return node["options"][index]["value"]
            default:
                let value = JSON.number(position)
                return self.position(value) != nil ? value : nil
            }
        }
    }

    static let storageKey = "firefly.inline.controls.v1"
    static let capacity = 64

    private let controls: [Control]
    private let initial: [String: JSON]
    private let key: String?
    private let defaults: UserDefaults
    private let slot: Slot?
    private var pending: Task<Void, Never>?
    @Published private(set) var inputs: [String: JSON]
    var hasControls: Bool { !controls.isEmpty }
    var modified: Bool { inputs != initial }

    init(root: JSON, stateKey: String?, defaults: UserDefaults = .standard, slot: Slot? = nil) {
        self.slot = slot
        var found: [Control] = []
        func visit(_ item: JSON) {
            switch item["type"].string {
            case "stack", "row": item["children"].array.forEach(visit)
            case "toggle", "choice", "slider", "number", "details", "tabs":
                if let id = item["id"].string { found.append(Control(id: id, node: item)) }
                if item["type"].string == "details" { item["children"].array.forEach(visit) }
                if item["type"].string == "tabs" {
                    for option in item["options"].array { option["children"].array.forEach(visit) }
                }
            default: break
            }
        }
        visit(root)
        let seed = Dictionary(found.map { ($0.id, $0.initial) }, uniquingKeysWith: { first, _ in first })
        self.controls = found
        self.initial = seed
        self.inputs = seed
        self.defaults = defaults
        // A new answer at the same slot (including regenerated or edited content) starts clean.
        // Use a deterministic digest rather than hashValue, which changes on every launch.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard !found.isEmpty, let stateKey, !stateKey.isEmpty,
              let data = try? encoder.encode([JSON.string(stateKey), root]) else {
            key = nil
            return
        }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        key = digest
        let saved = slot?.record
        let matching = saved?.key == digest ? saved : Self.read(defaults).first(where: { $0.key == digest })
        guard let record = matching,
              record.positions.count == found.count else { return }
        var restored = seed
        for (control, position) in zip(found, record.positions) {
            guard let value = control.value(at: position) else { return }
            restored[control.id] = value
        }
        inputs = restored
        slot?.record = record
    }

    func edit(_ values: [String: JSON]) {
        guard values != inputs, values.count == controls.count,
              controls.allSatisfy({ $0.position(values[$0.id] ?? .null) != nil }) else { return }
        inputs = values
        guard let key else { return }
        if let slot {
            slot.record = modified ? Record(key: key, positions: controls.compactMap { $0.position(values[$0.id] ?? .null) }) : nil
        }
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flush()
        }
    }

    func reset() {
        edit(initial)
        flush()
    }

    /// Also called on scroll-off and backgrounding so the final gesture isn't lost.
    func flush() {
        guard pending != nil, let key else { return }
        pending?.cancel()
        pending = nil
        var records = Self.read(defaults).filter { $0.key != key }
        if modified {
            let positions = controls.compactMap { $0.position(inputs[$0.id] ?? .null) }
            guard positions.count == controls.count else { return }
            records.insert(Record(key: key, positions: positions), at: 0)
        }
        if records.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(Array(records.prefix(Self.capacity))) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private static func read(_ defaults: UserDefaults) -> [Record] {
        guard let data = defaults.data(forKey: storageKey), data.count <= 65_536,
              let records = try? JSONDecoder().decode([Record].self, from: data),
              records.count <= capacity else { return [] }
        return records
    }
}
