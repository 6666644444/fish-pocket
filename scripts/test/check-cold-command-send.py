#!/usr/bin/env python3
"""Replay the app's actual composer send entry point with a held catalog RPC."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "app/DshIOS/Views/ComposerView.swift").read_text()
match = re.search(r"(?ms)^    private func send\(_ gesture: ComposerModel\.Gesture.*?^    }$", source)
if not match:
    raise SystemExit("Composer view send entry point not found")

fixture = r"""
import Foundation

#if os(Linux)
extension String {
    init(localized: String) { self = localized }
}
#endif

@MainActor final class ComposerModel {
    enum Gesture { case preferred }
    var text = "/compact"
    var referenceDraftNeedsReview = false
    var attachments = [String]()
    var issued = [String]()
    func submit(_ gesture: Gesture, context: ComposerContext, clearField: @escaping @MainActor () -> Void) {
        issued.append((context.resolve(line: text) != nil ? "command:" : "prompt:") + text)
    }
}
@MainActor final class Probe {
    var ready = true
    func allows(_ composer: ComposerModel, requireTail: Bool = false) -> Bool { ready }
}
@MainActor final class App {
    var reports = [String]()
    func showToast(_ text: String) { reports.append(text) }
}
enum Haptics { static func tap() {} }

@MainActor final class ComposerContext {
    struct Descriptor { let builtinName: String }
    var commandsLoaded = false
    let permissionOptions: [String] = []
    var suspended: CheckedContinuation<Bool, Never>?
    var activeReads = 0

    func loadCommands(_ model: Int, app: App) async {
        activeReads += 1
        let ok = await withCheckedContinuation { suspended = $0 }
        commandsLoaded = ok
        activeReads -= 1
    }

    func resolve(line: String) -> (Descriptor, String)? {
        commandsLoaded && line == "/compact" ? (Descriptor(builtinName: "compact"), line) : nil
    }
}
@MainActor @propertyWrapper final class StateStub<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
@MainActor struct Driver {
    let composer = ComposerModel()
    let context = ComposerContext()
    let app = App()
    let editorProbe = Probe()
    @StateStub var showEditor = false
    let model = 1
    @StateStub var showModels = false
    @StateStub var showFiles = false
    enum PickerPanel { case files }
    func presentAttachmentPicker(_ panel: PickerPanel) { showFiles = true }
    @StateStub var showPermissions = false
    @StateStub var focused = false
    func openLogExport() {}
    func clearFocusedTextInput() {}

    func tapSend() { send(.preferred) }

    func waitForRead() async {
        for _ in 0..<1000 {
            if context.suspended != nil { return }
            await Task.yield()
        }
        fatalError("catalog was not requested")
    }

    func finishRead(_ ok: Bool) async {
        guard let suspended = context.suspended else { fatalError("no catalog read") }
        context.suspended = nil
        suspended.resume(returning: ok)
        for _ in 0..<1000 {
            if context.activeReads == 0 { break }
            await Task.yield()
        }
        await Task.yield()
    }
    __SEND__
}

@main enum Regression {
    @MainActor static func main() async {
        var failures = 0
        func expect(_ result: Bool, _ name: String) {
            print(result ? "PASS \(name)" : "FAIL \(name)")
            if !result { failures += 1 }
        }

        let changed = Driver()
        changed.tapSend()
        await changed.waitForRead()
        changed.composer.text = "new draft, not submitted"
        changed.composer.attachments = ["new receipt"]
        await changed.finishRead(true)
        expect(changed.composer.issued.isEmpty, "catalog completion cannot submit a different draft")
        expect(changed.composer.text == "new draft, not submitted" && changed.composer.attachments == ["new receipt"], "new draft and attachment stay intact")

        let failed = Driver()
        failed.tapSend()
        await failed.waitForRead()
        await failed.finishRead(false)
        expect(failed.composer.issued.isEmpty && failed.composer.text == "/compact", "failed lookup cannot degrade a command into a prompt")

        let valid = Driver()
        valid.tapSend()
        await valid.waitForRead()
        await valid.finishRead(true)
        expect(valid.composer.issued.isEmpty, "warm-up only; submitting still requires a tap")
        valid.tapSend()
        expect(valid.composer.issued == ["command:/compact"], "explicit second tap runs command once")

        let alreadyWarm = Driver()
        alreadyWarm.context.commandsLoaded = true
        alreadyWarm.tapSend()
        expect(alreadyWarm.composer.issued == ["command:/compact"], "warm catalog executes first time")
        let plain = Driver()
        plain.composer.text = "plain text"
        plain.tapSend()
        expect(plain.composer.issued == ["prompt:plain text"], "ordinary text sends without a catalog")
        let blocked = Driver()
        blocked.context.commandsLoaded = true
        blocked.editorProbe.ready = false
        blocked.tapSend()
        expect(blocked.composer.issued.isEmpty && blocked.composer.text == "/compact", "marked/pending editor cannot submit")
        blocked.editorProbe.ready = true
        blocked.composer.referenceDraftNeedsReview = true
        blocked.tapSend()
        expect(blocked.composer.issued.isEmpty, "unverified references cannot run a command")
        blocked.composer.text = "/model"
        blocked.tapSend()
        expect(!blocked.showModels && blocked.composer.text == "/model", "review also precedes local command consumption")
        blocked.composer.referenceDraftNeedsReview = false
        blocked.showEditor = true
        blocked.composer.text = "edited in the sheet"
        blocked.tapSend()
        expect(blocked.composer.issued.isEmpty, "underlying composer cannot submit through an open editor")
        exit(failures == 0 ? 0 : 1)
    }
}
"""

with tempfile.TemporaryDirectory(prefix="cold-command-check-") as tmp:
    path = Path(tmp) / "Regression.swift"
    path.write_text(fixture.replace("__SEND__", match[0]))
    output = path.with_suffix("")
    subprocess.run([*(sys.argv[1:] or ["xcrun", "swiftc"]), "-module-cache-path", str(Path(tmp) / "modules"), "-parse-as-library", str(path), "-o", str(output)], check=True)
    subprocess.run([str(output)], check=True)
