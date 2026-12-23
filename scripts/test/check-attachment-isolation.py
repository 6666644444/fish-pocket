#!/usr/bin/env python3
"""Exercise real message admission, rejection and asynchronous attachment handoff without UIKit or I/O."""
from pathlib import Path
import subprocess, sys, tempfile, re
ios = Path(__file__).resolve().parents[2] / "app/DshIOS"
model = (ios/"Models/ComposerModel.swift").read_text()
view = (ios/"Views/ComposerView.swift").read_text()
recent = (ios/"Views/RecentPhotos.swift").read_text()
drop = (ios/"Views/ComposerDrop.swift").read_text()
paste = (ios/"Views/ComposerPaste.swift").read_text()
def section(source, first, after):
    start = source.index(first)
    return source[start:source.index(after, start)]
def method(source, name):
    return re.search(r"(?ms)^    (?:private )?(?:static )?func " + name + r"\(.*?^    }$", source)[0]

fixture = r"""
import Foundation
import Observation
#if os(Linux)
extension String { init(localized value: String) { self = value } }
#endif
struct Attachment: Equatable { let attachmentId: String }
struct DraftAttachment {
    enum Kind { case image(String, URL, String), file, reading }
    enum Upload { case ready(String), failed(String) }
    let id = UUID()
    let name: String
    var kind = Kind.file
    var upload: Upload?
    var stored: Attachment?
    init(name: String) { self.name = name; upload = .ready(name) }
    func removeCopy() {}
}
__PENDING__
__ROW__
struct EngineError: Error { let code: String; let message: String; let detail: JSON }
enum Haptics { static func error() {} }
enum SentAnimations { static func keep(_ file: URL, for id: String) {} }
enum PetDefaults { static let isEnabled = false }
enum ShareSuggestions { static func didSend(in id: String, app: App) {} }
@MainActor final class App {
    var reports = [String]()
    func bubbleRises() {}
    func showToast(_ message: String) { reports.append(message) }
}
struct ComposerContext {
    let busyEnter = "steer"
    struct Descriptor { let name: String; let definitionId: String; let hint: String?; let acceptsAttachments: Bool }
    func resolve(line: String) -> (Descriptor,String)? { nil }
}
@MainActor final class Session {
    var observedTurn: Int? = 5
    var running = false
    var replies = [CheckedContinuation<Void, Error>]()
    var issued = [[String]]()
    func keepPreview(_ image: String, for id: String) {}
    func clearDeskPetCompletion() {}
    func prompt(content: [JSON], steer: Bool, requestId: String, observed: Int?, authorize: (() throws -> Void)? = nil) async throws {
        try authorize?()
        precondition(observed == (steer ? observedTurn : nil))
        issued.append(content.compactMap { $0["receiptId"].string ?? $0["text"].string })
        try await withCheckedThrowingContinuation { replies.append($0) }
    }
    func updateQueue(_ row:QueueRow, action:JSON) async throws {
        precondition(row.id=="queued-a" && action["kind"].string=="remove")
        precondition(row.observation()["requestId"].string != nil && row.observation()["lane"].string == row.lane)
        try await withCheckedThrowingContinuation { replies.append($0) }
    }
    func reject() {
        replies.removeFirst().resume(throwing: EngineError(code: "session/attachment-invalid",
            message: "unsupported image", detail: ["details":["reason":"MODEL_DOES_NOT_SUPPORT_IMAGES"]]))
    }
    func accept() { replies.removeFirst().resume() }
}
@MainActor @Observable final class ComposerModel {
    let host = Session(), app = App(), sessionId = "A"
    var session: Session? { host }
    var executing = false
    var pending = [PendingSubmission]()
    var bubbleIds = Set<String>()
    var libraryAssets = [UUID:String]()
    enum Gesture { case preferred, steer, queue }
    func persistDraft() {}
    func recordDeskPetInput() {}
    func errorText(_ e: Error) -> String { "refused" }
    func execute(_ line: String, draft: String, clearField: () -> Void) { fatalError("not a command") }
    func addFile(_ name: String) { attachments.append(DraftAttachment(name: name)) }
    func noteLibraryAsset(_ asset: String?) {}
    func addImage(data: Data) -> String? { addFile(String(decoding:data, as:UTF8.self)); return nil }
    func addImage(_ name:String) -> String? { addFile(name); return nil }
    func readMovie(_ f: @escaping (@escaping (Progress)->Void) async throws -> URL) { fatalError() }
    func prepareA() { text="A"; quotes=["quote A"]; addFile("A.pdf"); addFile("A.png") }
    var focusRequest=0
    func requestFocus() { focusRequest += 1 }
    var inbox: JSON = [:]
    func projection(_ name:String)->JSON { inbox }
    func quoteB() { quotes=["quote B"] }
    func send() { submit(.preferred, context:ComposerContext()) {} }
    var files:[String] { attachments.map(\.name) }
    func removeImage() { attachments.removeAll { $0.name=="A.png" } }
    func addFiles(_ files:[URL]) { for file in files { addFile(file.lastPathComponent) } }
    func addStagedFile(_ file:URL) { addFile(file.lastPathComponent) }
    func addLongText(_ text:String) { addFile("long.txt") }
    func recent(_ item: PhotosPickerItem) async -> String? { await addLibraryItem(item,asset:"image") }
    __RECENT__
    __DRAFT__
}
@MainActor final class PhotosPickerItem {
    var isMovie = false
    var itemIdentifier:String? = nil
    var read:CheckedContinuation<Data?, Never>?
    func loadTransferable(type: Data.Type) async throws -> Data? { await withCheckedContinuation {read=$0} }
    func loadMovie(started: @escaping (Progress)->Void) async throws -> URL { fatalError() }
    func deliver(_ name:String) { read!.resume(returning:Data(name.utf8)) }
}
@MainActor final class NSItemProvider {
    var file:CheckedContinuation<URL?,Never>?
    func hasItemConformingToTypeIdentifier(_ type:String)->Bool { false }
}
enum UTType {
    struct Kind { let identifier = "folder" }
    static let folder = Kind()
}
@MainActor final class FileManager {
    static let `default`=FileManager()
    var cleaned=[URL]()
    func removeItem(at url:URL)throws { cleaned.append(url) } // No file operations.
}
@MainActor enum ImagePaste {
    enum Pasted { case image(Data),file(URL),longText(String),failed }
    typealias Handler=(Pasted)->Void
    class UITextView { var receive:Handler? }
    static func attach(to view:UITextView, accepts: @escaping ()->Bool, prepare: @escaping @MainActor () ->Handler) { view.receive = prepare() }
    __PASTE__
}
// Shared storage like SwiftUI State, without UIKit or an actual picker.
@MainActor @propertyWrapper final class Field<T> {
    var wrappedValue:T
    init(wrappedValue:T) { self.wrappedValue=wrappedValue }
}
@MainActor struct Binding<T> {
    let get:()->T
    let set:(T)->Void
    var wrappedValue: T { get { get() } nonmutating set { set(newValue) } }
}
@MainActor struct Picker {
    @Field var composer = ComposerModel()
    @Field var attachmentOwner:ComposerModel? = nil
    @Field var pickerOrigin:ComposerModel.AttachmentPick? = nil
    __PANEL__
    @Field private var pickerPanel: PickerPanel? = nil
    @Field private var pickerPhotos: [PhotosPickerItem] = []
    @Field var showEditor=false
    @Field var showTray=false
    var app: App { composer.app }
    @Field var leaving: (() -> Void)? = nil
    func leaveTray(then body: @escaping () -> Void) { leaving = body }
    init() { connectAttachmentOwner() }
    func open(fromTray:Bool=false) { presentAttachmentPicker(.files,fromTray:fromTray) }
    func switchTo(_ next: ComposerModel) { composer=next; connectAttachmentOwner() }
    func disappear() { disconnectAttachmentOwner() }
    func systemPhotos() -> (Binding<Bool>, Binding<[PhotosPickerItem]>) {
        presentAttachmentPicker(.photos)
        let origin = pickerOrigin!
        return (presenting(.photos,for:origin), photoSelection(for:origin))
    }
    func systemFiles() -> (Binding<Bool>, (Result<[URL],Error>)->Void) {
        presentAttachmentPicker(.files)
        let origin = pickerOrigin!
        return (presenting(.files,for:origin), { result in
            __FILES_GUARD__
            composer.addFiles(urls) // Synthetic URLs only. Don't query metadata.
        })
    }
    func systemCamera() -> (Binding<Bool>, (String)->Void) {
        presentAttachmentPicker(.camera)
        let origin = pickerOrigin!
        return (presenting(.camera,for:origin), { image in
            __CAMERA__
        })
    }
    func pick(_ items: PhotosPickerItem...) -> Task<Void,Never> {
        presentAttachmentPicker(.photos)
        let origin = pickerOrigin!
        precondition(claimPicker(origin))
        return Task { await self.loadPhotos(items,origin:origin) }
    }
    func files(_ items:[String],origin:ComposerModel.AttachmentPick) {
        guard claimPicker(origin) else {return}
        for item in items {composer.addFile(item)}
    }
    static func isFile(_ p:NSItemProvider)->Bool { true }
    static func text(of p:NSItemProvider) async->String? {nil}
    static func file(of p:NSItemProvider) async->URL? {await withCheckedContinuation {p.file=$0}}
    func dropping(_ p:NSItemProvider)->Task<Void,Never>{
        let origin = composer.beginAttachmentPick()
        return Task { await self.add([p],origin:origin) }
    }
    __DROP__
    __PICKER__
}
@main @MainActor struct Check {
    static var errors = 0, count = 0
    static func expect(_ ok: Bool,_ name:String) {
        if !ok { errors += 1; print("FAIL",name) }
        count += 1
    }
    static func wait(_ condition: ()->Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(ContinuousClock.now < deadline,"task failed to progress")
            await Task.yield()
        }
    }
    static func issueA(_ c:ComposerModel) async {
        c.prepareA(); c.send()
        await wait { !c.host.replies.isEmpty }
        expect(c.host.issued == [["A.pdf","A.png","> quote A\n\nA"]], "A has its own attachment and quote")
    }

    static func queued(_ body:String = "A", file:Bool = false, steer:Bool = false) async -> (ComposerModel,QueueRow) {
        let c=ComposerModel()
        c.host.running=true
        c.text=body
        if file { c.addFile("A.pdf") }
        c.submit(steer ? .steer : .queue,context:ComposerContext()) {}
        await wait { !c.host.replies.isEmpty }
        let id=c.pending[0].id
        var blocks=[JSON]()
        if file { blocks.append(["type":"file","name":"A.pdf"]) }
        if !body.isEmpty { blocks.append(["type":"text","text":.string(body)]) }
        let lane=steer ? "next-step" : "next-turn"
        c.inbox = [lane: [["id":"queued-a","source":["kind":"user","rpcId":.string(id)],"content":.array(blocks)]]]
        c.host.accept()
        return (c,(c.queueRows + c.steerRows)[0])
    }
    static func cancel(_ c:ComposerModel, _ row:QueueRow, fail:Bool=false, whileWaiting:()->Void = {}) async {
        let operation=Task { await c.withdrawQueued(row) }
        await wait { !c.host.replies.isEmpty }
        whileWaiting()
        if fail { c.host.reject() } else { c.host.accept() }
        await operation.value
    }
    static func checkWithdrawals() async {
        let (fresh,row)=await queued()
        await cancel(fresh,row)
        expect(fresh.text=="A" && fresh.failedDraftCount==0 && fresh.focusRequest==1 &&
               fresh.host.issued.count==1, "unchanged empty draft receives withdrawn A once, not resent")

        let (active,a)=await queued()
        await cancel(active,a) { active.text="B"; active.addFile("B.pdf"); active.quoteB() }
        expect(active.text=="B" && active.files==["B.pdf"] && active.quotes==["quote B"] &&
               active.focusRequest==0 && active.failedDraftCount==1, "late withdrawal preserves all of B: \(active.text.debugDescription)")
        active.restoreNextFailedDraft()
        active.send(); await wait { !active.host.replies.isEmpty }
        expect(active.host.issued.last==["B.pdf","> quote B\n\nB"],"explicit send of B does not include cancelled A: \(active.host.issued.last!)")
        active.host.accept()

        let (prior,b)=await queued(steer:true)
        prior.addFile("B.pdf")
        await cancel(prior,b)
        expect(prior.text.isEmpty && prior.files==["B.pdf"] && prior.failedDraftCount==1, "already occupied steered composer")

        let (vacant,c)=await queued()
        vacant.text="edited"; vacant.text=""
        await cancel(vacant,c)
        expect(vacant.text.isEmpty && vacant.failedDraftCount==1,"typing followed by clear before withdrawal is not untouched")
        vacant.restoreNextFailedDraft()
        expect(vacant.text=="A" && vacant.failedDraftCount==0 && vacant.host.issued.count==1,"explicit separate recovery without sending")

        let (choosing,d)=await queued()
        let ticket=choosing.beginAttachmentPick()
        await cancel(choosing,d)
        expect(choosing.ownsAttachmentPick(ticket) && choosing.text.isEmpty && choosing.failedDraftCount==1,
               "even an invisible file selection before the tap reserves B")
        let (switched,e)=await queued()
        await cancel(switched,e) { switched.endAttachmentPicks() }
        expect(switched.text.isEmpty && switched.focusRequest==0 && switched.failedDraftCount==1,
               "leaving the composer during cancellation never refocuses or fills it")

        let (fileOnly,f)=await queued("",file:true)
        await cancel(fileOnly,f)
        expect(fileOnly.isEmpty && fileOnly.failedDraftCount==0 && fileOnly.app.reports.count==1,
               "cannot restore retired attachment receipts or create empty recovery entries")
        let (partial,g)=await queued("> old quote\n\nA",file:true)
        await cancel(partial,g) { partial.text="B" }
        partial.text=""
        partial.restoreNextFailedDraft()
        expect(partial.text=="> old quote\n\nA" && partial.quotes.isEmpty && partial.files.isEmpty &&
               partial.app.reports.count==1,"recover available wire text, do not fabricate quote chips or a file receipt")
        let (alreadyRunning,h)=await queued()
        await cancel(alreadyRunning,h,fail:true) { alreadyRunning.text="B" }
        expect(alreadyRunning.text=="B" && alreadyRunning.failedDraftCount==0 &&
               alreadyRunning.app.reports.count==1,"unsuccessful removal never restores a running request")
    }
    static func main() async {
        await checkWithdrawals()
        // Capture actual binding closures before the old presentation is closed.
        // Model the former picker writing its result AFTER a fresh one is presented.
        let v=Picker()
        let first=v.systemPhotos()
        first.0.wrappedValue=false
        v.composer.text="first"; v.composer.send()
        await wait{ !v.composer.host.replies.isEmpty }; v.composer.host.accept()
        v.composer.text="second"
        let current=v.systemPhotos(), obsolete=PhotosPickerItem()
        first.0.wrappedValue=false
        expect(!first.0.wrappedValue && current.0.wrappedValue,"old dismissal doesn't close new picker")
        let before=v.app.reports.count
        first.1.wrappedValue=[obsolete]
        expect(v.app.reports.count==before+1 && v.composer.files.isEmpty,
               "old selection setter rejected instead of consuming the new ticket")
        let f=PhotosPickerItem(), g=PhotosPickerItem()
        current.0.wrappedValue=false // dismissal may arrive before the selection
        current.1.wrappedValue=[f,g]
        let returned = current.1.wrappedValue
        expect(returned.count == 2 && returned[0] === f && returned[1] === g && first.1.wrappedValue.isEmpty,
               "only this Photos picker reads back its confirmed selection")
        await wait{f.read != nil}; v.composer.text += " edited"; f.deliver("first-valid")
        await wait{g.read != nil}; g.deliver("second-valid")
        await wait{v.composer.files.count==2}
        expect(obsolete.read==nil && v.composer.files==["first-valid","second-valid"] &&
               v.composer.text=="second edited","new picker still delivers all valid items after ordinary edits")
        let idle=Picker()
        idle.composer.text="untouched"
        let empty=idle.systemPhotos()
        empty.1.wrappedValue=[]
        empty.0.wrappedValue=false
        expect(idle.composer.files.isEmpty && idle.app.reports.isEmpty && idle.composer.text=="untouched",
               "empty/cancelled picker is a no-op")
        let reopened=idle.systemPhotos()
        empty.1.wrappedValue=[obsolete]
        expect(reopened.0.wrappedValue && idle.app.reports.count==1 && idle.composer.files.isEmpty,
               "cancel/reopen within the same draft isolates the selection")
        let files=Picker(), doc=URL(fileURLWithPath:"/synthetic/doc")
        let aFiles=files.systemFiles(); aFiles.0.wrappedValue=false
        let bFiles=files.systemFiles()
        aFiles.0.wrappedValue=false; aFiles.1(.success([doc]))
        expect(bFiles.0.wrappedValue && files.composer.files.isEmpty,"stale Files callback and dismissal")
        bFiles.0.wrappedValue=false; bFiles.1(.success([doc,doc.appendingPathExtension("pdf")]))
        expect(files.composer.files==["doc","doc.pdf"],"same Files selection all received")
        let camera=Picker()
        let c1=camera.systemCamera(); c1.0.wrappedValue=false
        let c2=camera.systemCamera()
        c1.0.wrappedValue=false; c1.1("earlier")
        expect(c2.0.wrappedValue && camera.composer.files.isEmpty,"stale Camera callback and dismissal")
        c2.1("now"); c2.0.wrappedValue=false
        expect(camera.composer.files==["now"],"current camera can complete before dismissal")
        let overlay=Picker()
        let ticket=overlay.composer.beginAttachmentPick()
        overlay.showEditor=true; overlay.disappear(); overlay.showEditor=false
        overlay.showTray=true; overlay.disappear(); overlay.showTray=false
        expect(overlay.composer.ownsAttachmentPick(ticket),"covering the composer with its own editor/tray keeps the draft")
        overlay.disappear()
        expect(!overlay.composer.ownsAttachmentPick(ticket),"genuine composer departure revokes the draft")
        let none = ComposerModel()
        await issueA(none)
        none.host.reject()
        await wait { none.pending.isEmpty }
        expect(none.files == ["A.pdf","A.png"] && none.text=="A" && none.quotes==["quote A"], "untouched composer retains failed A for retry")
        none.removeImage(); none.send()
        await wait { !none.host.replies.isEmpty }
        expect(none.host.issued.last == ["A.pdf","> quote A\n\nA"], "retrying the same draft intentionally keeps A.pdf and quote")
        none.host.accept()
        let active = ComposerModel()
        await issueA(active)
        active.text="B"; active.addFile("B.txt")
        active.host.reject()
        await wait {active.pending.isEmpty}
        active.send()
        await wait { !active.host.replies.isEmpty }
        expect(active.host.issued.last == ["B.txt","B"] && active.failedDraftCount == 1, "visible B stays independent")
        active.host.accept()

        let a = Picker(), b = PhotosPickerItem()
        let c = a.composer
        await issueA(c)
        let readingB = a.pick(b)
        await wait { b.read != nil }
        c.host.reject()
        await wait { c.pending.isEmpty }
        b.deliver("B.photo"); await readingB.value
        expect(c.files == ["B.photo"] && c.text.isEmpty && c.quotes.isEmpty && c.failedDraftCount==1, "B import started before A rejection: \(c.files) \(c.quotes)")
        c.text="B"; c.send()
        await wait { !c.host.replies.isEmpty }
        expect(c.host.issued.last == ["B.photo","B"], "the next B prompt contains no A data: \(c.host.issued.last!)")
        c.host.accept()

        let p = Picker(), i = PhotosPickerItem()
        let h = p.composer
        h.text="first"
        let old = p.pick(i)
        await wait { i.read != nil }
        h.send()
        await wait { !h.host.replies.isEmpty }
        h.host.accept()
        h.text="second"; h.addFile("B.txt")
        i.deliver("first.photo"); await old.value
        h.send()
        await wait { !h.host.replies.isEmpty }
        expect(h.host.issued.last == ["B.txt","second"],"A picker cannot flow into B: \(h.host.issued.last!)")
        h.host.accept()

        let recent=ComposerModel(), photo=PhotosPickerItem()
        recent.text="old"
        let r=Task { await recent.recent(photo) }
        await wait { photo.read != nil }
        recent.send()
        await wait { !recent.host.replies.isEmpty }; recent.host.accept()
        recent.text="next";photo.deliver("old.photo"); _=await r.value
        expect(recent.files.isEmpty,"late recent photo: \(recent.files)")
        let drop=Picker(), provider=NSItemProvider()
        drop.composer.text="old"
        let d=drop.dropping(provider)
        await wait {provider.file != nil}
        drop.composer.send()
        await wait { !drop.composer.host.replies.isEmpty }; drop.composer.host.accept()
        drop.composer.text="next"
        provider.file!.resume(returning:URL(fileURLWithPath:"/synthetic/drop.pdf"))
        await d.value
        expect(drop.composer.files.isEmpty,"late file drop: \(drop.composer.files)")
        let pasting=ComposerModel(), fake=ImagePaste.UITextView()
        pasting.text="old"
        ImagePaste.attach(to:fake, into:pasting, showToast:{_ in})
        let deliver=fake.receive!
        pasting.send()
        await wait { !pasting.host.replies.isEmpty }; pasting.host.accept()
        pasting.text="next"
        deliver(.file(URL(fileURLWithPath:"/synthetic/paste.pdf")))
        expect(pasting.files.isEmpty,"late file paste: \(pasting.files)")
        expect(FileManager.default.cleaned.count == 2, "late drop and staged copy released")
        let good=ComposerModel(), paste=ImagePaste.UITextView()
        ImagePaste.attach(to:paste, into:good, showToast:{_ in})
        let sameCopy=URL(fileURLWithPath:"/synthetic/new/proof.pdf")
        paste.receive?(.file(sameCopy)); paste.receive?(.file(sameCopy))
        expect(good.files == ["proof.pdf"] && FileManager.default.cleaned.count == 2,
               "duplicate paste callback must not delete an accepted copy")
        let legal = Picker()
        let x=PhotosPickerItem(), y=PhotosPickerItem()
        legal.composer.text="same draft"
        let batch=legal.pick(x,y)
        await wait{x.read != nil}; legal.composer.text += " edited"; x.deliver("one")
        await wait{y.read != nil}; legal.composer.addFile("concurrent"); y.deliver("two"); await batch.value
        expect(legal.composer.files == ["one","concurrent","two"] && legal.composer.text=="same draft edited",
               "ordinary edits, multiple selections, prior upload progress do not invalidate the batch")
        let duplicate = legal.pickerOrigin!
        legal.files(["extra"],origin:duplicate)
        expect(!legal.composer.files.contains("extra"),"a completion is consumed once")
        let disconnected = Picker(), waitFile = PhotosPickerItem()
        let receipt=disconnected.pick(waitFile)
        await wait {waitFile.read != nil}
        disconnected.composer.endAttachmentPicks()
        waitFile.deliver("closed"); await receipt.value
        expect(disconnected.composer.files.isEmpty,"closed composer")
        let restore=Picker()
        await issueA(restore.composer)
        restore.open()
        let outstanding = restore.pickerOrigin!
        restore.composer.host.reject(); await wait {restore.composer.pending.isEmpty}
        expect(restore.composer.isEmpty && restore.composer.failedDraftCount==1, "pending Files selection reserves B")
        restore.composer.restoreNextFailedDraft()
        restore.files(["B.txt"],origin:outstanding)
        expect(restore.composer.files==["A.pdf","A.png"] && restore.composer.quotes==["quote A"] && restore.composer.text=="A",
               "explicit A recovery is complete, older B selection does not enter A")
        let switched=Picker()
        switched.open()
        let past=switched.pickerOrigin!, original=switched.composer
        switched.switchTo(ComposerModel())
        switched.files(["old"],origin:past)
        expect(switched.composer.files.isEmpty && original.files.isEmpty && !switched.composer.claimAttachmentPick(past),
               "different composer cannot claim, even for equal session ID")
        switched.open(fromTray:true)
        switched.switchTo(ComposerModel()); switched.leaving?()
        expect(switched.pickerOrigin==nil,"old tray callback does not launch another picker")
        let aba=ComposerModel()
        await issueA(aba)
        aba.text="edit"; aba.text=""
        aba.host.reject(); await wait{aba.pending.isEmpty}
        expect(aba.failedDraftCount==1 && aba.isEmpty,"edited then cleared B is still a new draft")
        aba.restoreNextFailedDraft()
        expect(aba.files==["A.pdf","A.png"] && aba.text=="A" && aba.quotes==["quote A"],"A remains recoverable after ABA")
        print("attachment isolation:",count-errors,"passed,",errors,"failed")
        if errors>0 {exit(1)}
    }
}
"""
draft = "\n".join([
    section(model,"    @ObservationIgnored private(set) var voiceDraftRevision:", "    private(set) var kuroCatStroke"),
    section(model,"    private(set) var quotes:", "    /// The library photo"),
    section(model,"    private struct FailedDraft", "    @ObservationIgnored private var uploadTasks"),
    section(model,"    var queueRows:", "    /// Local echoes still waiting"),
    section(model,"    var uploadsPending:", "    /// Nothing the main"),
    *(method(model,name) for name in ("submit","sendMessage","retryableAttachments","invalidatingReceipt",
                                      "restoreFailed","restoreNextFailedDraft","content","retire","withdrawQueued")),
])
presenter = section(view,"    private func attachmentPresenter(", "    private var composerContent:")
for required in ("attachmentPresenter(for: origin).id(ObjectIdentifier(origin))",
                 "selection: photoSelection(for: origin)", "presenting(.photos, for: origin)",
                 "presenting(.camera, for: origin)", "presenting(.files, for: origin)"):
    if required not in view: raise SystemExit("missing presenter isolation: "+required)
fixture = (fixture.replace("__PENDING__",section(model,"struct PendingSubmission:", "/// One attachment"))
           .replace("__ROW__",section(model,"struct QueueRow:","/// The session's goal"))
           .replace("__RECENT__",method(recent,"addLibraryItem")).replace("__DROP__",method(drop,"add"))
           .replace("__PASTE__",method(paste,"attach"))
           .replace("__PANEL__",section(view,"private enum PickerPanel", "\n"))
           .replace("__FILES_GUARD__",section(presenter,"guard case .success(let urls)", "\n"))
           .replace("__CAMERA__",section(presenter,"CameraPicker { image in", "\n                }").split("image in",1)[1])
           .replace("__DRAFT__",draft)
           .replace("__PICKER__",section(view,"    private func connectAttachmentOwner()", "\n}\n\nextension PhotosPickerItem")))
with tempfile.TemporaryDirectory(prefix="attachment-replay-") as tmp:
    path=Path(tmp)/"Replay.swift"; path.write_text(fixture)
    output=path.with_suffix("")
    subprocess.run([*(sys.argv[1:] or ["xcrun","swiftc"]),"-module-cache-path",str(Path(tmp)/"cache"),
                    "-parse-as-library",str(ios/"Core/JSON.swift"),
                    *(str(ios/"Models"/p) for p in ("SessionMentionDraft.swift","DraftReferenceRecord.swift","MessageQuotes.swift")),
                    str(path),"-o",str(output)],check=True)
    subprocess.run([str(output)],check=True,timeout=30)
