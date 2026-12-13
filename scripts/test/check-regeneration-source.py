"""Exercise actual regeneration selection and admission with a controlled transport."""
import pathlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
source = root / "app/DshIOS/Models"
timeline = (source / "Timeline.swift").read_text()
model = (source / "SessionModel.swift").read_text()
resolver = timeline[timeline.index("struct RegenerationSource:"):timeline.index("/// The answer to a question")]
start = model.index("    @ObservationIgnored private var regenerating")
end = model.index("    /// A model has answered here", start)
admission = model[start:end].replace("@ObservationIgnored ", "")
harness = r'''
import Foundation

#if os(Linux)
extension String {
    init(localized value: String) { self = value }
}
#endif

struct Attachment: Equatable { let id: String }
enum TimelineItem {
    case user(Int, String, [Attachment], String?)
    case assistant(Int, [String], Date?, Date?)
    case trigger, questionReply, moderated, notice
    var id: String {
        switch self {
        case .assistant(let turn, _, let start, _): return "a\(turn)-\(start?.timeIntervalSince1970 ?? 0)"
        default: return ""
        }
    }
}
enum Part: ExpressibleByStringLiteral, Equatable {
    case string(String)
    init(stringLiteral value: String) { self = .string(value) }
}
enum Network: Error { case acknowledgementLost }
struct EngineError: Error { let code: String }
@MainActor final class Harness {
    var items: [TimelineItem] = []
    var deskPetWorking = false
    var error: String?
    var warnings = [String]()
    var transmissions = [(content: [[String: Part]], id: String)]()
    var beforeAuthorization: (() -> Void)?
    var failACK = false
    func toast(_ message: String, duration: Double = 4) { warnings.append(message) }
    func prompt(content: [[String: Part]], steer: Bool, requestId: String, authorize: (() throws -> Void)? = nil) async throws {
        precondition(!steer)
        await Task.yield()
        beforeAuthorization?()
        try authorize?()
        transmissions.append((content, requestId))
        if failACK { throw Network.acknowledgementLost }
    }
    ADMISSION
}

@main struct Checks {
    @MainActor static func main() async {
        var passes = 0
        func check(_ condition: Bool, _ name: String) {
            guard condition else { fatalError(name) }
            passes += 1
        }

        let end = Date(timeIntervalSince1970: 8)
        let earlier = TimelineItem.assistant(9, [], nil, end)
        let reply = TimelineItem.assistant(10, [], end, end)
        let steerReply = TimelineItem.assistant(10, [], nil, end)
        let a = TimelineItem.user(1, " A ", [], "a")
        let b = TimelineItem.user(2, "B", [], "b")
        let blank = TimelineItem.user(3, " \n ", [], "blank")
        let file = TimelineItem.user(4, "", [.init(id:"A.pdf")], "file")
        let mixed = TimelineItem.user(5, "with photo", [.init(id:"photo")], "mixed")
        func resolve(_ items: [TimelineItem], _ index: Int) -> RegenerationSource? {
            RegenerationSource.resolve(replyIndex: index, in: items)
        }

        let plain = resolve([a,reply], 1)!
        check(plain.text == " A " && plain.userSeq == 1 && plain.requestID == "a", "exact text and source")
        check(resolve([a,earlier,file,reply], 3)?.attachments == [.init(id:"A.pdf")], "file-only must not select A")
        check(resolve([a,earlier,mixed,reply], 3)?.text == "with photo", "mixed original source")
        check(resolve([a,blank,reply], 2) == nil, "blank is a boundary")
        check(resolve([a,earlier,reply], 2) == nil, "older turn is a boundary")
        check(resolve([a,steerReply,reply], 2) == plain, "same-turn continuation keeps input")
        check(resolve([a,steerReply,b,reply], 3)?.userSeq == 2, "steered turn uses its new user message")
        check(resolve([a,.trigger,reply], 2) == nil, "trigger isn't an old draft")
        check(resolve([a,.moderated,reply], 2) == nil, "moderated message isn't an old draft")
        check(resolve([a,.questionReply,reply], 2) == nil, "question response isn't a standalone prompt")
        check(resolve([reply], 0) == nil, "don't infer paged-out input")
        check(resolve([a,reply,b], 1) == nil, "already superseded reply")
        check(resolve([a,.assistant(10, [], nil,nil)], 1) == nil, "reply must be closed")
        check(resolve([a,reply,.notice], 1) == plain, "notices leave source intact")
        check(!plain.matches([.user(7, " A ", [], "another"),reply]), "same text isn't same request")

        let h = Harness()
        h.items = [a,reply]
        await h.regenerate(plain) { false }
        check(h.transmissions.isEmpty, "stale screen cannot send")
        h.deskPetWorking = true
        await h.regenerate(plain) { true }
        check(h.transmissions.isEmpty, "a pending send cannot overlap regeneration")
        h.deskPetWorking = false
        for original in [file,mixed] {
            h.items = [a,earlier,original,reply]
            await h.regenerate(resolve(h.items, 3)!) { true }
        }
        check(h.transmissions.isEmpty && h.warnings.count == 2, "no partial file or mixed submission")
        h.items = [a,reply]
        h.beforeAuthorization = { h.items.append(b) }
        await h.regenerate(plain) { true }
        check(h.transmissions.isEmpty, "newer input arriving while resolving route")
        h.items = [a,reply]
        var current = true
        h.beforeAuthorization = { current = false }
        await h.regenerate(plain) { current }
        check(h.transmissions.isEmpty, "selection changed while resolving route")
        h.beforeAuthorization = nil

        h.failACK = true
        await h.regenerate(plain) { true }
        h.failACK = false
        await h.regenerate(plain) { true }
        await h.regenerate(plain) { true }
        check(h.transmissions.count == 2, "same response cannot send again after acceptance")
        check(h.transmissions[0].id == h.transmissions[1].id, "retry of lost acknowledgement is idempotent")
        check(h.transmissions[1].content == [["type":"text","text":" A "]], "original text sent unchanged")
        print("Regeneration selection/admission: \(passes) passed")
    }
}
'''
compiler = ["xcrun", "swiftc"] if shutil.which("xcrun") else ["swiftc"]
with tempfile.TemporaryDirectory(prefix="firefly-regeneration-") as work:
    file = pathlib.Path(work) / "main.swift"
    run = pathlib.Path(work) / "run"
    file.write_text(resolver + harness.replace("ADMISSION", admission))
    subprocess.run([*compiler, "-swift-version", "6", "-module-cache-path", str(pathlib.Path(work) / "module-cache"), "-parse-as-library", str(file), "-o", str(run)], check=True)
    subprocess.run([str(run)], check=True)
