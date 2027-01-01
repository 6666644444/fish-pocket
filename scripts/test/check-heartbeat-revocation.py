"""Exercise the real iOS Heartbeat model with an offline, controllably delayed plugin RPC."""
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
ios = root / "app/DshIOS"
bot = (ios / "Models/BotModel.swift").read_text()
order = bot[bot.index("    private static func outdatedState("):bot.index("    func refreshState() async")]
bot = bot[bot.index("struct BotInfo:"):bot.index("/// One group chat.")]
model = (ios / "Models/HeartbeatBotBindings.swift").read_text()
model = model[model.index("/// Keeps "):model.index("/// Binds upstream")]
# Never touch the user's real preferences. Every scenario gets a fresh private suite.
model = model.replace("UserDefaults.standard", "Suite.defaults")
fixture = r"""
import Foundation
import Observation

@MainActor enum RecoveryProfile {
    static var live: String?
    static func localKey(_ key: String) -> String { live.map { key + "." + $0 } ?? key }
}
@MainActor enum Suite {
    static let key = "Firefly.Heartbeat.Test.\(UUID())"
    static let defaults = UserDefaults(suiteName: key)!
    static func reset() { defaults.removePersistentDomain(forName: key) }
}
@MainActor struct LearningClient {
    let engine: EngineClient
    func call(_ name: String) async throws -> JSON { [:] }
}
@MainActor final class EngineClient {
    var rows: [String: JSON] = [:]
    var home: JSON = .null
    var adds = [String](), deletes = [String]()
    var hold: String?, pause: CheckedContinuation<Void, Never>?
    var reject = false, loseACK = false, falseACK = false, retain = false
    var failReadback = false, reads = 0
    var oldServer = false, missingReceipt = false, wrongReceipt = false, unsafeDeletes = 0
    var readFailure = false, corrupt = false, empty = false, duplicate = false
    func heartbeatRPC(_ name: String, args: [String: JSON] = [:]) async throws -> JSON {
        let target = args["sessionId"]?.string ?? ""
        if hold == name || (hold == "remove-flight" && name.hasPrefix("bindings.remove")) {
            hold = nil
            await withCheckedContinuation { pause = $0 }
        }
        switch name {
        case "status": return ["homeSessionId": home]
        case "bindings.get":
            reads += 1
            if readFailure { throw URLError(.notConnectedToInternet) }
            if corrupt { return [:] }
            let current = empty ? [] : Array(rows.values)
            return ["bindings": .array(duplicate ? current + current : current)]
        case "bindings.add":
            adds.append(target)
            var binding = args
            binding["addedAt"] = rows[target]?["addedAt"] ?? .string("original")
            rows[target] = .object(binding)
            if loseACK { throw URLError(.timedOut) }
            return .object(binding)
        case "bindings.remove", "bindings.removeIfCurrent":
            if name == "bindings.remove" { unsafeDeletes += 1 }
            else {
                guard !oldServer, home.string != target, args["homeSessionId"] == home,
                      let expected = args["expected"], rows[target] == expected else { throw URLError(.badServerResponse) }
            }
            let receipt = rows[target]
            deletes.append(target)
            if reject { throw URLError(.notConnectedToInternet) }
            let found = rows[target] != nil
            if failReadback { readFailure = true }
            if !retain { rows.removeValue(forKey: target) }
            if loseACK { throw URLError(.timedOut) }
            var reply: [String: JSON] = ["removed": .bool(!falseACK && found), "homeReset": .bool(home.string == target)]
            if !missingReceipt { reply["receipt"] = wrongReceipt ? .string("other") : receipt }
            return .object(reply)
        default: preconditionFailure("unexpected RPC \(name)")
        }
    }
    func waitForHold() async {
        for _ in 0..<10000 {
            if pause != nil { return }
            await Task.yield()
        }
        preconditionFailure("no controlled RPC")
    }
    func release() {
        let pending = pause
        pause = nil
        pending!.resume()
    }
}
extension HeartbeatBotBindings {
    func drain() async { _ = try? await syncTask?.value }
}
@main @MainActor enum Tests {
    typealias H = HeartbeatBotBindings
    static let all = H.BotRule(deliver: true, observe: true)
    static let off = H.BotRule(deliver: false, observe: false)
    static let a = bot("a", "session-a"), b = bot("b", "session-b")
    static let rotated = bot("a", "session-a2", ["session-a"])
    static func bot(_ id: String, _ target: String, _ parts: [String] = []) -> BotInfo {
        BotInfo(json: ["id": .string(id), "sessionId": .string(target), "parts": .array(parts.map(JSON.string))])
    }
    static func row(_ target: String) -> JSON {
        // A genuine pre-epoch Heartbeat 2.3.0 row still has addedAt.
        ["sessionId": .string(target), "deliver": true, "observe": true, "addedAt": "original"]
    }
    static var checks = 0, failed = 0
    static func expect(_ ok: Bool, _ label: String) {
        checks += 1
        if !ok { print("FAIL \(label)"); failed += 1 }
    }
    static func write(_ h: H, _ rpc: EngineClient, _ rule: H.BotRule?,
                      _ bot: BotInfo = a, team: [BotInfo] = [a, b]) async -> Bool {
        do { try await h.setRule(rule, for: bot.id, bots: team, engine: rpc); return true }
        catch { return false }
    }
    static func pair() -> (H, EngineClient) { Suite.reset(); return (H(), EngineClient()) }
    static func main() async {
        defer { Suite.reset() }
        do {
            let (current, engine) = pair()
            _ = await write(current, engine, all)
            RecoveryProfile.live = "imported"
            let imported = H(), fresh = EngineClient()
            imported.synchronize([a, b], engine: fresh)
            await imported.drain()
            expect(imported.rules.isEmpty && fresh.adds.isEmpty, "import never assumes a device grant")
            _ = await write(imported, fresh, .init(deliver: true, observe: false))
            expect(H().rules["a"]?.observe == false, "new permission belongs to its restored profile")
            RecoveryProfile.live = nil
            expect(H().rules["a"] == all, "undo preserves the device permission")
        }
        do {
            let (h, rpc) = pair()
            h.synchronize([a, b], engine: rpc); await h.drain()
            expect(h.rules == ["a": all] && rpc.adds == [a.sessionId], "fresh seed")
            _ = await write(h, rpc, nil)
            h.synchronize([a, b], engine: rpc); await h.drain()
            expect(rpc.rows.isEmpty && h.rules.isEmpty, "explicit disable persists")
        }
        for deliver in [true, false] {
            let (h, rpc) = pair()
            rpc.rows["session-ordinary"] = row("session-ordinary")
            _ = await write(h, rpc, all)
            _ = await write(h, rpc, .init(deliver: deliver, observe: !deliver))
            expect(rpc.rows[a.sessionId]?["observe"].bool == !deliver, "partial \(deliver)")
            let ok = await write(h, rpc, off)
            expect(ok && rpc.rows[a.sessionId] == nil && h.rules.isEmpty, "two buttons \(deliver)")
            expect(rpc.rows["session-ordinary"] != nil, "unrelated reminder \(deliver)")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            _ = await write(h, rpc, nil)
            let next = H()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(rpc.rows.isEmpty && next.rules.isEmpty, "no auto-seed after explicit off")
        }
        for mode in ["rejected", "missing", "lost", "retained", "read", "empty", "invalid"] {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.reject = mode == "rejected"; rpc.falseACK = mode == "missing"
            rpc.loseACK = mode == "lost"; rpc.retain = mode == "retained"
            rpc.readFailure = mode == "read"; rpc.empty = mode == "empty"; rpc.corrupt = mode == "invalid"
            let ok = await write(h, rpc, nil)
            expect(!ok && h.rules.isEmpty && H().rules.isEmpty, "uncertain \(mode): local off, no remote success")
            rpc.reject = false; rpc.falseACK = false; rpc.loseACK = false; rpc.retain = false
            rpc.readFailure = false; rpc.empty = false; rpc.corrupt = false
            let next = H()
            next.synchronize([], engine: rpc); await next.drain()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(rpc.rows.isEmpty && next.rules.isEmpty, "restart \(mode) retries without reseed")
        }
        do {
            let (h, rpc) = pair()
            rpc.hold = "bindings.get"
            h.synchronize([a], engine: rpc); await rpc.waitForHold()
            let stop = Task { await write(h, rpc, nil) }
            while !Suite.defaults.bool(forKey: "dsh.chat.heartbeat.autoBoundMain.v1") { await Task.yield() }
            rpc.release(); _ = await stop.value; await h.drain()
            expect(rpc.rows.isEmpty && rpc.adds.isEmpty && H().rules.isEmpty, "stale seed read")
        }
        do {
            let (h, rpc) = pair()
            rpc.hold = "bindings.add"
            h.synchronize([a], engine: rpc); await rpc.waitForHold()
            let stop = Task { await write(h, rpc, nil) }
            while h.rules["a"] != nil { await Task.yield() }
            rpc.release(); _ = await stop.value; await h.drain()
            expect(rpc.rows.isEmpty && H().rules.isEmpty, "late seed write compensated")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.hold = "bindings.add"
            h.synchronize([rotated], engine: rpc); await rpc.waitForHold()
            let latest = bot("a", "session-a3")
            h.synchronize([latest], engine: rpc)
            rpc.release(); await h.drain()
            expect(Set(rpc.rows.keys) == [latest.sessionId], "rotation while previous move in flight, history pruned")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.failReadback = true
            let ok = await write(h, rpc, nil)
            expect(!ok && h.pending && H().pending, "ACK but failed readback remains pending")
            rpc.readFailure = false
            let next = H()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(!next.pending && rpc.deletes == [a.sessionId], "resume verified receipt without a second destructive call")
        }
        for mode in ["false", "lost"] {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.falseACK = mode == "false"; rpc.loseACK = mode == "lost"
            _ = await write(h, rpc, nil)
            let next = H()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(next.pending && rpc.deletes == [a.sessionId], "absence after \(mode) ACK is ambiguous")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.empty = true
            let ok = await write(h, rpc, .init(deliver: false, observe: true))
            expect(!ok && h.pending && H().pending && rpc.adds.count == 1, "ambiguous empty must not overwrite a known binding")
            rpc.empty = false
            let next = H()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(!next.pending && rpc.rows[a.sessionId]?["deliver"].bool == false, "partial restriction recovered after restart")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.reject = true
            h.synchronize([rotated], engine: rpc); await h.drain()
            expect(h.pending && Set(rpc.rows.keys) == [a.sessionId], "failed cleanup must not duplicate reminders")
            rpc.reject = false
            h.synchronize([rotated], engine: rpc, retry: true); await h.drain()
            expect(!h.pending && Set(rpc.rows.keys) == [rotated.sessionId], "recovered segment receives reminders once")
            let reads = rpc.reads
            h.synchronize([rotated], engine: rpc); await h.drain()
            expect(rpc.reads == reads, "unchanged successful team does not poll bindings")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.duplicate = true
            let ok = await write(h, rpc, off)
            expect(!ok && h.pending && rpc.deletes.isEmpty, "duplicate engine rows fail closed")
        }
        for mode in ["home", "overlap", "lease"] {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            if mode == "home" { rpc.home = .string(a.sessionId) }
            if mode == "lease" {
                var changed = rpc.rows[a.sessionId]!.object
                changed["addedAt"] = "new-owner"
                rpc.rows[a.sessionId] = .object(changed)
            }
            let team = mode == "overlap" ? [a, bot("b", "session-b", [a.sessionId])] : [a]
            let ok = await write(h, rpc, off, team: team)
            expect(!ok && rpc.deletes.isEmpty && h.pending, "protect \(mode)")
        }
        do {
            let (h, rpc) = pair()
            rpc.loseACK = true
            let added = await write(h, rpc, all)
            expect(!added && h.pending && !rpc.rows.isEmpty, "attempt tracked before lost add ACK")
            rpc.loseACK = false
            let next = H()
            let ok = await write(next, rpc, nil, team: [])
            expect(ok && rpc.rows.isEmpty && !next.pending, "known in-flight target survives an empty team")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all, b)
            rpc.hold = "bindings.add"
            let old = Task { await write(h, rpc, all) }
            await rpc.waitForHold()
            let stop = Task { await write(h, rpc, off) }
            while h.rules["a"] != nil { await Task.yield() }
            let partial = H.BotRule(deliver: false, observe: true)
            let on = Task { await write(h, rpc, partial) }
            while h.rules["a"] != partial { await Task.yield() }
            rpc.release()
            let results = await (old.value, stop.value, on.value)
            expect(!results.0 && !results.1 && results.2, "superseded choices cannot report success")
            expect(H().rules == ["a": partial, "b": all] && rpc.rows["session-a"]?["deliver"].bool == false
                    && rpc.rows["session-b"]?["deliver"].bool == true, "ABA partial final choice preserves another bot")
        }
        do {
            let (old, rpc) = pair()
            rpc.hold = "bindings.add"
            let began = Task { await write(old, rpc, all) }
            await rpc.waitForHold()
            old.invalidate()
            let next = H()
            let stop = Task { await write(next, rpc, nil) }
            while next.rules["a"] != nil { await Task.yield() }
            expect(H().rules.isEmpty, "new generation saves local OFF before old request completes")
            rpc.release()
            let results = await (began.value, stop.value)
            let refused = await write(old, rpc, all)
            expect(!results.0 && results.1 && !refused && rpc.rows.isEmpty && H().rules.isEmpty, "retired engine cannot overwrite a new choice")
        }
        do {
            let (h, rpc) = pair()
            rpc.hold = "bindings.get"
            h.synchronize([a], engine: rpc)
            await rpc.waitForHold()
            h.synchronize([b], engine: rpc)
            h.synchronize([a], engine: rpc)
            rpc.release()
            await h.drain()
            expect(rpc.adds == [a.sessionId] && h.rules == ["a": all], "team A/B/A seed executes once")
        }
        do {
            Suite.reset()
            let key = "dsh.chat.heartbeat.botBindings.v1"
            Suite.defaults.set(try! JSONEncoder().encode(["a": all]), forKey: key)
            let rpc = EngineClient()
            rpc.rows = [a.sessionId: row(a.sessionId), b.sessionId: row(b.sessionId)]
            let h = H()
            expect(h.rules == ["a": all], "v1 enabled rule retained")
            _ = await write(h, rpc, nil)
            let rolledBack = try! JSONDecoder().decode([String: H.BotRule].self, from: Suite.defaults.data(forKey: key)!)
            expect(rolledBack.isEmpty && Set(rpc.rows.keys) == [b.sessionId], "v1 rollback mirror, never auto-remove unrelated binding")
            Suite.reset()
            Suite.defaults.set(Data("{}".utf8), forKey: key)
            let empty = H()
            let clean = EngineClient()
            empty.synchronize([a], engine: clean); await empty.drain()
            expect(clean.adds.isEmpty, "legacy explicit empty does not count as first install")
            Suite.defaults.set(Data("invalid".utf8), forKey: key)
            let broken = H()
            broken.synchronize([a], engine: clean); await broken.drain()
            expect(broken.pending && clean.adds.isEmpty && Suite.defaults.data(forKey: key) == Data("invalid".utf8),
                   "corrupt preferences stay untouched, never auto-seed")
        }
        do {
            Suite.reset()
            let key = "dsh.chat.heartbeat.botBindings.v1"
            Suite.defaults.set(try! JSONEncoder().encode(["a": all]), forKey: key)
            let h = H(), rpc = EngineClient()
            rpc.rows = [a.sessionId: row(a.sessionId)]
            rpc.readFailure = true
            _ = await write(h, rpc, nil)
            rpc.readFailure = false
            let next = H()
            next.synchronize([bot("a", "session-later")], engine: rpc); await next.drain()
            expect(!next.pending && rpc.rows.isEmpty, "v1 offline revocation remembers the last target before any await")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            var replacement = rpc.rows[a.sessionId]!.object
            replacement["addedAt"] = "different"
            rpc.rows[a.sessionId] = .object(replacement)
            _ = await write(h, rpc, all, b)
            _ = await write(h, rpc, nil)
            expect(rpc.deletes.isEmpty && rpc.rows[a.sessionId] != nil, "unrelated write cannot adopt a changed lease")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            _ = await write(h, rpc, nil)
            rpc.rows[a.sessionId] = row(a.sessionId)
            let next = H()
            next.synchronize([a], engine: rpc); await next.drain()
            expect(next.pending && rpc.rows[a.sessionId] != nil, "do not silently erase an externally recreated binding")
            let ok = await write(next, rpc, nil)
            expect(ok && !next.pending && rpc.rows.isEmpty, "explicit removal of the reappearing binding")
        }
        do {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.hold = "status"
            let task = Task { await write(h, rpc, off) }
            await rpc.waitForHold()
            var changed = rpc.rows[a.sessionId]!.object
            changed["addedAt"] = "replaced-during-preflight"
            rpc.rows[a.sessionId] = .object(changed)
            rpc.release()
            let ok = await task.value
            expect(!ok && rpc.deletes.isEmpty && h.pending, "lease must still match after the home check")
        }
        do {
            let (h, rpc) = pair()
            rpc.rows = [a.sessionId: row(a.sessionId), b.sessionId: row(b.sessionId)]
            h.synchronize([a,b], engine: rpc); await h.drain()
            expect(h.rules.isEmpty && rpc.adds.isEmpty && rpc.deletes.isEmpty, "legacy or external rows never auto-adopted")
            try! await h.inspect(engine: rpc)
            expect(h.engineSessions == Set(rpc.rows.keys), "manual inspection exposes unmanaged rows")
            let ok = await write(h, rpc, nil)
            expect(ok && Set(rpc.rows.keys) == [b.sessionId], "manual opt-out of just one old binding")
        }
        do {
            let (h, rpc) = pair()
            rpc.hold = "bindings.get"
            let inspection = Task { try await h.inspect(engine: rpc) }
            await rpc.waitForHold()
            _ = await write(h, rpc, all)
            rpc.empty = true
            rpc.release()
            try! await inspection.value
            expect(h.engineSessions == [a.sessionId], "late settings read cannot overwrite current binding summary")
        }
        do {
            let older: JSON = ["revision": 3]
            expect(outdatedState(older, requested: 2, current: 4), "out-of-order team refresh cannot revert a rotation")
            expect(!outdatedState(older, requested: 4, current: 4), "restored store may have a lower revision")
            expect(!outdatedState(older, requested: 1, current: 2), "a genuinely newer team must be applied")
        }
        for mode in ["epoch", "home", "replacement", "legacy-server", "unknown-field", "missing-stamp", "missing-flag",
                     "missing-epoch", "wrong-receipt", "missing-receipt"] {
            let (h, rpc) = pair()
            _ = await write(h, rpc, all)
            rpc.rows[b.sessionId] = row(b.sessionId)
            let other = rpc.rows[b.sessionId]
            var prior = rpc.rows[a.sessionId]!.object
            prior["fireflyDeliverEpoch"] = "old-delivery"
            prior["fireflyObserveEpoch"] = "old-observation"
            prior["fireflyObserveFrom"] = .null
            if mode == "unknown-field" { prior["other"] = true }
            if mode == "missing-stamp" { prior.removeValue(forKey: "addedAt") }
            if mode == "missing-flag" { prior.removeValue(forKey: "deliver") }
            if mode == "missing-epoch" { prior.removeValue(forKey: "fireflyObserveEpoch") }
            rpc.rows[a.sessionId] = .object(prior)
            rpc.oldServer = mode == "legacy-server"
            rpc.missingReceipt = mode == "missing-receipt"
            rpc.wrongReceipt = mode == "wrong-receipt"
            let race = ["epoch", "home", "replacement"].contains(mode)
            if race { rpc.hold = "remove-flight" }
            let stop = Task { await write(h, rpc, off) }
            if race {
                await rpc.waitForHold()
                if mode == "home" { rpc.home = .string(a.sessionId) }
                if mode == "epoch" { prior["fireflyDeliverEpoch"] = "re-enabled" }
                if mode == "replacement" { prior["addedAt"] = "new-owner" }
                rpc.rows[a.sessionId] = .object(prior)
                rpc.release()
            }
            let ok = await stop.value
            let missing = rpc.missingReceipt || rpc.wrongReceipt
            let protected = missing ? rpc.rows[a.sessionId] == nil : rpc.rows[a.sessionId] == .object(prior)
            expect(!ok && h.pending && h.rules.isEmpty && protected && rpc.rows[b.sessionId] == other && rpc.unsafeDeletes == 0,
                   "conditional revocation fails closed: \(mode)")
            let next = H()
            next.synchronize([a,b], engine: rpc); await next.drain()
            expect(next.pending && next.rules.isEmpty && rpc.rows[b.sessionId] == other &&
                (missing || rpc.rows[a.sessionId] == .object(prior)), "do not re-adopt changed binding on restart: \(mode)")
            if rpc.oldServer {
                rpc.oldServer = false
                next.synchronize([a,b], engine: rpc, retry: true); await next.drain()
                expect(!next.pending && rpc.rows[a.sessionId] == nil && rpc.rows[b.sessionId] == other,
                       "old server stays pending until a compatible server supports exact removal")
            }
        }
        do {
            Suite.reset()
            let key = "dsh.chat.heartbeat.bindingLedger.v2"
            let legacy = #"{"a":{"disabled":true,"verifiedOff":false,"sessions":["session-a"],"stamps":{"session-a":"original"},"removalReceipts":[]}}"#
            Suite.defaults.set(Data(legacy.utf8), forKey: key)
            let h = H(), rpc = EngineClient()
            rpc.rows = [a.sessionId: row(a.sessionId), b.sessionId: row(b.sessionId)]
            h.synchronize([a,b], engine: rpc); await h.drain()
            expect(h.readable && !h.pending && rpc.rows[a.sessionId] == nil && rpc.rows[b.sessionId] == row(b.sessionId)
                && !H().pending && rpc.unsafeDeletes == 0, "v2 ledger without leases migrates in place")
        }
        print("Heartbeat bindings: \(checks - failed)/\(checks) passed")
        if failed != 0 { exit(1) }
    }
}
"""
compiler = ["xcrun", "swiftc"] if shutil.which("xcrun") else ["swiftc"]
with tempfile.TemporaryDirectory(prefix="firefly-heartbeat-") as d:
    work = Path(d)
    source = work / "Harness.swift"
    exe = work / "run"
    source.write_text(fixture + "\n" + bot + "\n" + model + "\nextension Tests {\n" + order + "}\n")
    subprocess.run([*compiler, "-swift-version", "6", "-module-cache-path", str(work / "cache"),
                    "-parse-as-library", str(ios / "Core/JSON.swift"), str(source), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], timeout=30, check=True)
