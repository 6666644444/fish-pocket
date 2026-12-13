from pathlib import Path
import re,sys,subprocess,tempfile
root=Path(__file__).resolve().parents[2]
ios=root/"app/DshIOS"
code=(ios/"Models/ComposerModel.swift").read_text()
fields=code[code.index("    private var referenceState:"):code.index("    private(set) var kuroCatStroke")]
submit=re.search(r"^    func submit\(.*?^    }",code,re.M|re.S)[0]
types=r"""
import Foundation
@MainActor final class AppModel {
    var notices: [String] = []
    func showToast(_ text: String) { notices.append(text) }
}
extension String { init(localized: String) { self=localized } }
struct ComposerContext {
    let busyEnter: String
    struct Descriptor { let name: String; let definitionId: String; let hint: String?; let acceptsAttachments: Bool }
    func resolve(line: String) -> (Descriptor,String)? {
        let valid = line.hasPrefix("/命令 ") || line.hasPrefix("/alias ")
        guard valid else {return nil}
        return (.init(name:"alias",definitionId:"fixed",hint:"arg",acceptsAttachments:false),
                "/alias "+String(line.dropFirst(line.prefix{$0 != " "}.count+1)))
    }
}
struct Attachment {
    enum Upload { case failed, done }
    enum Kind { case reading, file }
    let upload: Upload; let kind: Kind
}
struct Session { let running: Bool }
@MainActor final class Harness {
    let app = AppModel()
    var session: Session? = nil
    enum Gesture { case preferred, queue, steer }
    var voiceDraftRevision: UInt64 = 0
    var executing = false
    var uploadsPending = false
    var isEmpty: Bool { text.isEmpty }
    var attachments: [Attachment] = []
    var quotes: [String] = []
    var last: String? = nil
    var sent: String? = nil
    var attachmentSignal: Bool = false
    var events = 0
    var changes = 0
    func recordDeskPetInput() { changes += 1 }
    func persistDraft() { events += 1 }
    func sendMessage(_ draft: String, quotes: [String], steer: Bool, running: Bool, expandedBody: String) {
        last = expandedBody; sent = draft; attachmentSignal = !quotes.isEmpty
    }
    func execute(_ line: String, draft: String, clearField: () -> Void) { last = line; sent = draft; clearField() }
    __MODEL__
}
@main enum Runner {
 static func main() throws {
    let h=Harness()
    let ctx = ComposerContext(busyEnter:"queue")
    let raw = "@[物理](dsh-session:IkEi)"
    let initial = "  /命令 @物"
    h.text = initial
    let p=h.referenceDraft
    let range=NSRange(location:initial.utf16.count-2,length:2)
    let selected=try p.selecting(range,title:"物理",sessionID:"A",raw:raw,at:p.revision)
    var passed=0
    func expect(_ cond: Bool,_ name:String) { precondition(cond,name); passed+=1 }
    expect(h.adoptReferenceDraft(selected,at:p.revision,needsReview:false,userEdit:true),"accept current commit")
    expect(h.text=="  /命令 @物理 " && h.changes==1,"visible text")
    expect(!h.adoptReferenceDraft(selected,at:p.revision,needsReview:false,userEdit:false),"stale commit")
    h.submit(.preferred,context:ctx){}
    expect(h.last=="/alias "+raw,"command expanded against untrimmed offsets")
    h.last=nil
    h.text="问题 @"
    expect(h.referenceDraftNeedsReview,"opaque write fails closed")
    h.submit(.preferred,context:ctx){}
    expect(h.last==nil && h.app.notices.count==1,"unreviewed draft stays local")
    h.useDraftAsPlainText()
    expect(!h.referenceDraftNeedsReview && h.text=="问题 @","explicit conversion leaves text")
    let plain=h.referenceDraft
    let reference=try plain.selecting(NSRange(location:plain.text.utf16.count-1,length:1),
                                      title:"物理",sessionID:"A",raw:raw,at:plain.revision)
    expect(h.adoptReferenceDraft(reference,at:plain.revision,needsReview:false,userEdit:false),"select after review")
    h.quotes=["@物理"]
    h.submit(.preferred,context:ctx){}
    expect(h.last=="问题 "+raw+" " && h.sent=="问题 @物理 " && h.attachmentSignal,"send separates chosen body and quote")
    h.last=nil
    h.submit(.preferred,context:ctx){h.text="新草稿"}
    expect(h.last==nil && h.text=="新草稿","change inside clear cannot send stale draft")
    h.text=""
    expect(!h.referenceDraftNeedsReview && h.referenceDraft.spans.isEmpty,"empty reset does not carry reference")
    print("Composer reference model: \(passed) passed")
 }
}
"""
with tempfile.TemporaryDirectory() as d:
 t=Path(d); f=t/"Probe.swift"; f.write_text(types.replace("__MODEL__",fields+"\n"+submit))
 exe=t/"test"
 inputs=[ios/"Core/JSON.swift",*(ios/"Models"/n for n in ("SessionMentionDraft.swift","DraftReferenceRecord.swift"))]
 subprocess.run([*(sys.argv[1:] or ["xcrun", "swiftc"]),"-swift-version","6","-parse-as-library","-module-cache-path",str(t/"cache"),*map(str,inputs),str(f),"-o",str(exe)],check=True)
 subprocess.run([str(exe)],check=True)
