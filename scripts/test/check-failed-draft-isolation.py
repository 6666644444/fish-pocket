#!/usr/bin/env python3
"""Replay the actual composer recovery logic with synthetic drafts and durable ACKs."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "app/DshIOS/Models/ComposerModel.swift").read_text()

def find(pattern):
    match = re.search(pattern, source, re.M | re.S)
    if not match:
        raise SystemExit(f"Recovery entry point not found: {pattern}")
    return match[0]

recovery = "\n".join([
    source[source.index("    private var referenceState:"):source.index("    private(set) var kuroCatStroke")],
    find(r"^    private struct FailedDraft \{.*?^    }"),
    find(r"^    private var failedDrafts:.*?\n    var canRestoreFailedDraft: [^\n]+"),
    find(r"^    var isEmpty: Bool [^\n]+"),
    *(find(fr"^    (?:private )?func {name}\(.*?^    }}") for name in
      ("restoreFailed", "restoreNextFailedDraft", "observe", "retire")),
])

fixture = r"""
import Foundation

struct DraftAttachment {
    let name: String
    func removeCopy() {}
}
struct Pending { let id: String }
final class Driver {
    var voiceDraftRevision: UInt64 = 0
    let sessionId = "conversation-1"
    func persistDraft() {}
    func recordDeskPetInput() {}
    var quotes: [String] = []
    var attachments: [DraftAttachment] = []
    var libraryAssets: [UUID: String] = [:]
    var pending: [Pending] = []
    var executing = false
    let asset = UUID()

    func reject(_ seq: Int, _ label: String) {
        let draft = try! SessionMentionDraft(text: label+" @").selecting(
            NSRange(location: label.utf16.count+1, length: 1), title: label,
            sessionID: "session-"+label, raw: raw(label), at: 0)
        restoreFailed(FailedDraft(requestId: "rq"+label, seq: seq, text: draft.text,
            quotes: ["quoted "+label], attachments: [.init(name: label+".pdf")],
            references: .ready(draft), assets: [asset: label]))
    }
    private func raw(_ label: String) -> String {
        let code = Data(("\"session-"+label+"\"").utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "@[\(label)](dsh-session:\(code))"
    }
    func eraseActiveDraft() {
        text = ""; quotes = []; attachments = []; libraryAssets = [:]
    }
    func has(_ label: String) -> Bool {
        text == label+" @"+label+" " && quotes == ["quoted "+label] && attachments.map(\.name) == [label+".pdf"]
            && referenceDraft.spans.count == 1 && referenceDraft.spans[0].sessionID == "session-"+label
            && (try? referenceDraft.expanded()) == label+" "+raw(label)+" " && libraryAssets == [asset:label]
    }
    func acknowledge(_ label: String) {
        observe(["type": "user/message", "data": ["source": ["kind": "user", "rpcId": .string("rq"+label)]]])
    }

    __METHODS__
}

@main enum Runner {
    static func main() {
        var failures = 0
        func expect(_ result: Bool, _ name: String) {
            print(result ? "PASS \(name)" : "FAIL \(name)")
            if !result { failures += 1 }
        }

        let live = Driver()
        live.reject(2, "B")
        live.reject(1, "A")
        expect(live.has("B") && live.failedDraftCount == 1, "rejecting A cannot mutate B")
        live.restoreNextFailedDraft()
        expect(live.has("B") && live.failedDraftCount == 1, "explicit restore cannot overwrite B")
        let stale = live.referenceDraft
        live.eraseActiveDraft()
        let emptyRevision = live.candidateDraftRevision
        live.restoreNextFailedDraft()
        expect(live.has("A") && live.failedDraftCount == 0, "A recovers as one unmerged snapshot")
        expect(live.candidateDraftRevision > emptyRevision
               && !live.referenceDraft.matches(body: stale.text, revision: stale.revision),
               "restored references belong to a fresh editor generation")

        let pending = Driver()
        pending.pending = [.init(id: "other")]
        pending.reject(2, "B")
        pending.reject(1, "A")
        expect(pending.isEmpty && pending.failedDraftCount == 2, "wait for other request")
        pending.pending = []
        pending.restoreNextFailedDraft()
        expect(pending.has("A") && pending.failedDraftCount == 1, "out-of-order failures stay separate")
        pending.acknowledge("B")
        expect(pending.has("A") && pending.failedDraftCount == 0, "durable ACK removes queued B only")
        pending.acknowledge("A")
        expect(pending.has("A"), "durable ACK never clobbers recovered text")

        let attachmentOnly = Driver()
        attachmentOnly.attachments = [.init(name: "live")]
        attachmentOnly.reject(1, "A")
        expect(attachmentOnly.attachments.map(\.name) == ["live"] && attachmentOnly.failedDraftCount == 1,
               "attachment-only B cannot receive A")
        exit(failures == 0 ? 0 : 1)
    }
}
"""

with tempfile.TemporaryDirectory(prefix="failed-draft-check-") as tmp:
    path = Path(tmp) / "Regression.swift"
    path.write_text(fixture.replace("__METHODS__", recovery))
    subprocess.run([*(sys.argv[1:] or ["xcrun", "swiftc"]), "-module-cache-path", str(Path(tmp) / "modules"),
                    "-parse-as-library", str(root / "app/DshIOS/Core/JSON.swift"),
                    *(str(root / "app/DshIOS/Models" / f) for f in ("SessionMentionDraft.swift", "DraftReferenceRecord.swift")),
                    str(path),
                    "-o", str(path.with_suffix(""))], check=True)
    subprocess.run([str(path.with_suffix(""))], check=True)
