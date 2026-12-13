"""Compile the actual native candidate identity and freshness helpers offline."""
import pathlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
ios = root / "app/DshIOS"
triggers = (ios / "Models/InputTrigger.swift").read_text().split("/// Fuzzy ranking", 1)[0]
composer = (ios / "Views/ComposerView.swift").read_text()
panel = (ios / "Views/CandidatePanel.swift").read_text()
scope = panel[panel.index("private struct ReferenceLookup:"):panel.index("/// What picking a candidate does")]
draft = composer[composer.index("    private struct CandidateDraftOrigin:"):composer.index("    private struct CandidateBrowse:")]
helpers = composer[composer.index("    private func candidateOrigin("):composer.index("    /// A panel pick replaces")]
stub = """
enum BotComposer: Equatable { case bot(String), room(String) }
enum CandidatePanel {
    struct Row { let id: String }
}
final class Session {
    var loaded = true
}
final class Draft {
    var text = "" { didSet { candidateDraftRevision &+= 1 } }
    var candidateDraftRevision: UInt64 = 0
}
"""
tests = r'''
    static func check() {
        let first = Harness()
        let second = Harness()
        var count = 0
        func expect(_ success: Bool, _ label: String) {
            precondition(success, label)
            count += 1
        }
        first.visibleCandidateComposer = ObjectIdentifier(first.composer)
        first.composer.text = "起草 @A"
        let a = TriggerHit.detect(in: first.composer.text)!
        let origin = first.candidateOrigin(for: a)
        expect(first.currentCandidate(origin), "ready draft")
        first.composer.text = "起草 @B"
        expect(!first.currentCandidate(origin), "changed token")
        first.composer.text = "起草 @A"
        expect(!first.currentCandidate(origin), "ABA must not revive a captured Return action")
        let updated = first.candidateOrigin(for: a)
        expect(first.currentCandidate(updated), "current draft still selectable")
        second.visibleCandidateComposer = ObjectIdentifier(second.composer)
        second.composer.text = first.composer.text
        expect(!second.currentCandidate(updated), "different composer cannot accept an old offer")
        first.visibleCandidateComposer = nil
        expect(!first.currentCandidate(updated), "disappeared composer")
        first.visibleCandidateComposer = ObjectIdentifier(first.composer)
        first.botComposer = .bot("B")
        expect(!first.currentCandidate(updated), "changed Bot scope")
        first.botComposer = nil
        first.model.loaded = false
        expect(!first.currentCandidate(updated), "model is not ready")

        func request(_ query: String, owner: ObjectIdentifier = ObjectIdentifier(first.model),
                     sessionID: String = "one", loaded: Bool = true,
                     bot: BotComposer? = nil, quoted: Bool = false, generation: UInt64 = 0) -> ReferenceLookup {
            ReferenceLookup(model: owner, sessionID: sessionID, loaded: loaded, bot: bot,
                            quoted: quoted, query: Array(query.utf16), generation: generation)
        }
        let results = ReferenceResult(lookup: request("A"), rows: [.init(id: "valid")])
        let empty = ReferenceResult(lookup: request("A"), rows: [])
        expect(results.rows(for: request("A"))?.first?.id == "valid", "only current rows")
        expect(empty.rows(for: request("A"))?.isEmpty == true, "current empty is a finished query")
        expect(empty.rows(for: request("B")) == nil, "stale empty must not become send")
        expect(results.rows(for: request("B")) == nil, "stale rows hidden")
        expect(results.rows(for: request("A", sessionID: "other")) == nil, "different session")
        expect(results.rows(for: request("A", owner: ObjectIdentifier(second.model))) == nil, "replacement model")
        expect(results.rows(for: request("A", loaded: false)) == nil, "loaded flag")
        expect(results.rows(for: request("A", bot: .room("B"))) == nil, "Bot or room scope")
        expect(results.rows(for: request("A", quoted: true)) == nil, "quoted matching is different")
        expect(results.rows(for: nil) == nil, "not a reference lookup")
        expect(results.rows(for: request("A", generation: 2)) == nil, "repeated query needs a current search")
        let unicode = ReferenceResult(lookup: request("é"), rows: [])
        expect(unicode.rows(for: request("e\u{301}")) == nil, "path encodings not conflated")
        expect(results.id != empty.id, "a replaced result invalidates old row actions")
        let prefix = "👩🏽‍💻e\u{301}\r\n"
        for token in ["@A", "@\"中文 路", "/模型", "@👨‍👧‍👧", "@", "/"] {
            let body = prefix + token
            let hit = TriggerHit.detect(in: body)!
            expect(hit.replacementRange(in: body) == NSRange(location: prefix.utf16.count, length: token.utf16.count),
                   "UTF-16 range for \(token)")
            var invalid = hit
            invalid.start = .max
            expect(invalid.replacementRange(in: body) == nil, "malformed start")
        }
        let nfc = TriggerHit.detect(in: "@é")!
        expect(nfc.replacementRange(in: "@e\u{301}") == nil, "canonical-equivalent but different query")
        expect(nfc.replacementRange(in: "@é ") == nil, "no stale suffix after whitespace")
        expect(nfc.replacementRange(in: "me@é") == nil, "email is not an active suffix")
        print("Candidate scope freshness: \(count) passed")
    }
'''
prefix = """
final class Harness {
    let composer = Draft()
    let model = Session()
    var botComposer: BotComposer?
    var visibleCandidateComposer: ObjectIdentifier?
"""
main = """
}
@main enum Runner {
    static func main() { Harness.check() }
}
"""
compiler = ["xcrun", "swiftc"] if shutil.which("xcrun") else ["swiftc"]
with tempfile.TemporaryDirectory(prefix="firefly-candidate-") as d:
    work = pathlib.Path(d)
    source = work / "main.swift"
    exe = work / "run"
    source.write_text(triggers + scope + stub + prefix + draft + helpers + tests + main)
    subprocess.run([*compiler, "-swift-version", "6", "-module-cache-path", str(work / "cache"),
                    "-parse-as-library", str(source), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
