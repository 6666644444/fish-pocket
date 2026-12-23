#!/usr/bin/env python3
"""Exercise the production command ACK against a controllable local RPC."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "app/DshIOS/Models/ComposerModel.swift").read_text()

def method(name):
    match = re.search(r"^    (?:private )?(?:static )?func " + name + r"\(.*?^    }", source, re.M | re.S)
    if not match:
        raise SystemExit(f"Composer method not found: {name}")
    return match[0]


command = "\n".join(method(name) for name in (
    "retryableAttachments", "invalidatingReceipt", "commandAttachments", "execute",
))

fixture = r"""
import Foundation

struct DraftAttachment {
    enum Kind { case file, image }
    enum Upload: Equatable { case ready(String), failed(String) }
    let id: Int
    var kind = Kind.file
    var upload: Upload? = .ready("old")
    var stored: String? = "old"
    var isImage: Bool { kind == .image }
    func removeCopy() {}
}
struct EngineError: Error { let code: String; let message: String; let detail: JSON }
@MainActor final class Session {
    var awaiting: CheckedContinuation<JSON, Error>?
    var sent: [Int] = []
    func executeCommand(_ line: String, attachments: [Int]) async throws -> JSON {
        sent = attachments
        return try await withCheckedThrowingContinuation { awaiting = $0 }
    }
    func complete(_ result: Result<JSON, Error>) {
        let wait = awaiting!
        awaiting = nil
        wait.resume(with: result)
    }
}
extension String {
    init(localized: String) { self = localized }
}
enum Haptics { static func error() {} }
func errorText(_ error: Error) -> String { "" }
struct App {
    func showToast(_ text: String) {}
}

@MainActor final class Driver {
    let rpc = Session()
    var session: Session? { rpc }
    let app = App()
    var candidateDraftRevision: UInt64 = 0
    var text = "" { didSet { candidateDraftRevision &+= 1 } }
    var attachments: [DraftAttachment] = []
    var executing = false
    var clears = 0
    func endAttachmentPicks() {}
    static func content(for attachments: [DraftAttachment], inlineImages: Bool) throws -> [Int] {
        attachments.map(\.id)
    }
    func issue() { execute(text, draft: text) { self.clears += 1 } }
    __COMMAND__
}

@main enum Runner {
    @MainActor static func main() async {
        var failures = 0
        var passes = 0
        func check(_ condition: Bool, _ name: String) {
            if condition { passes += 1 } else { failures += 1 }
            print(condition ? "PASS \(name)" : "FAIL \(name)")
        }

        let original = "/test café"
        for name in ["unchanged", "appended", "identical replacement", "ABA", "Unicode equivalent", "refused",
                     "unrelated", "new attachment"] {
            let driver = Driver()
            driver.text = original
            driver.attachments = [.init(id: 1)]
            driver.issue()
            while driver.rpc.awaiting == nil { await Task.yield() }
            switch name {
            case "appended": driver.text += " next"
            case "identical replacement": driver.text = original
            case "ABA": driver.text = "/test different"; driver.text = original
            case "Unicode equivalent": driver.text = "/test cafe\u{0301}"
            case "unrelated": driver.text = "next"
            case "new attachment": driver.attachments.append(.init(id: 2))
            default: break
            }
            let editedBody = Array(driver.text.utf8)
            let refused = name == "refused"
            driver.rpc.complete(.success(refused ? .null : [:]))
            while driver.executing { await Task.yield() }
            let unchanged = name == "unchanged" || name == "new attachment"
            let expectedBody: [UInt8] = unchanged ? [] : editedBody
            let expectedIDs: [Int] = refused ? [1] : (name == "new attachment" ? [2] : [])
            check(Array(driver.text.utf8) == expectedBody
                && driver.clears == (unchanged ? 1 : 0)
                && driver.attachments.map(\.id) == expectedIDs
                && driver.rpc.sent == [1], name)
        }
        for kind in ["result", "rejection", "timeout"] {
            let driver = Driver()
            driver.text = original
            driver.attachments = [.init(id: 1), .init(id: 2), .init(id: 3, kind: .image)]
            driver.issue()
            while driver.rpc.awaiting == nil { await Task.yield() }
            driver.attachments[1].upload = .ready("new")
            driver.attachments[1].stored = "new"
            switch kind {
            case "result":
                driver.rpc.complete(.success(["result": ["kind": "error",
                    "text": "File upload receipt is unknown for this session."]]))
            case "rejection":
                driver.rpc.complete(.failure(EngineError(code: "session/attachment-invalid",
                    message: "", detail: ["details": ["reason": "FILE_NOT_STAGED"]])))
            default:
                driver.rpc.complete(.failure(URLError(.timedOut)))
            }
            while driver.executing { await Task.yield() }
            let stale = driver.attachments.first
            let retry: Bool
            if case .failed = stale?.upload { retry = true } else { retry = false }
            check(driver.text == original && driver.clears == 0 && driver.rpc.sent == [1, 2, 3]
                && driver.attachments.map(\.id) == [1, 2, 3]
                && retry == (kind != "timeout")
                && stale?.stored == (kind == "timeout" ? "old" : nil)
                && driver.attachments[1].upload == .ready("new") && driver.attachments[1].stored == "new"
                && driver.attachments[2].upload == .ready("old"), kind)
        }
        print("Command draft ACK: \(passes) passed, \(failures) failed")
        if failures != 0 { Foundation.exit(1) }
    }
}
"""
swiftc = [sys.argv[1]] if len(sys.argv) > 1 else ["xcrun", "swiftc"]
with tempfile.TemporaryDirectory(prefix="firefly-command-ack-") as tmp:
    path = Path(tmp)
    (path / "Command.swift").write_text(fixture.replace("__COMMAND__", command))
    subprocess.run(swiftc + ["-parse-as-library", "-swift-version", "6", "-module-cache-path", str(path / "cache"),
                             str(root / "app/DshIOS/Core/JSON.swift"), str(path / "Command.swift"), "-o", str(path / "test")], check=True)
    subprocess.run([str(path / "test")], check=True)
