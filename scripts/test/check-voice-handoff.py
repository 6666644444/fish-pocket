#!/usr/bin/env python3
"""Replay real hold, recognition, optimistic clear and late authorization with synthetic I/O."""
from pathlib import Path
import subprocess
import sys
import tempfile

ios = Path(__file__).resolve().parents[2] / "app/DshIOS"
model = (ios / "Models/ComposerModel.swift").read_text()
view = (ios / "Views/ComposerView.swift").read_text()
call = (ios / "Call/VoiceCall.swift").read_text()
prompt = (ios / "Models/SessionModel.swift").read_text().split("func prompt(content:", 1)[1]
assert prompt.index("await modelCatalog?.adoptRoutableModel") < prompt.index("try authorize?()") < prompt.index("try await client.call(")


def section(source, first, after):
    start = source.index(first)
    return source[start:source.index(after, start)]


def method(source, name):
    start = source.index("func " + name + "(")
    return "private " * (name in ("sendMessage", "restoreFailed", "retire")) + source[start:source.index("\n    }", start) + 6]


fixture = r"""
import Foundation
import Observation
#if os(Linux)
extension String { init(localized value: String) { self = value } }
#endif

// No hardware or network. Stop and start can complete *after* cancellation.
@MainActor final class ReadAloud { static let shared = ReadAloud(); func stop() {} }
@MainActor final class VoicePreferences {
    static let shared = VoicePreferences()
    enum Source: String { case deepseek, volcengine }
    var source = Source.deepseek
}
enum AVAudioApplication {
    enum Permission { case granted }
    static let shared = Self.instance
    case instance
    var recordPermission: Permission { .granted }
}
enum VoiceError: Error { case microphoneDenied }
struct VolcCredential {}
enum VolcSpeech {
    static let shared = Self.instance
    case instance
    var configured: Bool { true }
    var credential: VolcCredential? { VolcCredential() }
}
@MainActor final class VolcStream {
    static var opens = 0, sends = 0
    var onText: (@Sendable (String) -> Void)?
    init(credential: VolcCredential) {}
    func send(audio: Data, last: Bool) { Self.sends += 1 }
    func close() {}
    func open() async throws { Self.opens += 1 }
    func result(timeout: Duration) async throws -> String { "result" }
}
@MainActor enum DeepSeekSpeech {
    static var uploads = 0
    static func wave(pcm: Data, sampleRate: Int) -> Data { pcm }
    static func transcribe(wav: Data) async throws -> String { uploads += 1; return "result" }
}
@MainActor final class MicCapture {
    var onLevel: ((Float) -> Void)?
    var onChunk: ((Data) -> Void)?
    static var starting: CheckedContinuation<Void, Never>?
    static var stopping: CheckedContinuation<Data, Never>?
    static var blockStop = false
    func start() async throws { await withCheckedContinuation { Self.starting = $0 } }
    func stop() async -> Data {
        guard Self.blockStop else { return Data() }
        Self.blockStop = false
        return await withCheckedContinuation { Self.stopping = $0 }
    }
}
__PROVIDERS__
@MainActor final class STT: SpeechTranscriber {
    var slowStart = false
    var starting: CheckedContinuation<Void, Error>?
    var finishing: CheckedContinuation<String, Error>?
    var failed: (@MainActor (Error) -> Void)?
    var partial: (@MainActor (String) -> Void)?
    func start(partial: @escaping @MainActor (String) -> Void, level: @escaping @MainActor (Float) -> Void,
               failed: @escaping @MainActor (Error) -> Void) async throws {
        self.partial = partial; self.failed = failed
        if slowStart { try await withCheckedThrowingContinuation { starting = $0 } }
    }
    func finish() async throws -> String { try await withCheckedThrowingContinuation { finishing = $0 } }
    func cancel() {}
}

struct Attachment: Equatable { let attachmentId: String }
struct EngineError: Error { let code: String; let message: String; let detail: JSON }
struct DraftAttachment {
    enum Kind { case image(String, URL, String), file }
    enum Upload { case ready, failed(String) }
    let id = UUID()
    var name = "A.pdf", kind = Kind.file, upload: Upload? = .ready, stored: Attachment?
    func removeCopy() {}
}
__PENDING__
enum Haptics {
    static func tap() {}
    static func error() {}
    static func firm() {}
}
enum SentAnimations { static func keep(_ file: URL, for id: String) {} }
enum MessageQuotes { static func compose(quotes: [String], text: String) -> String { (quotes + [text]).joined(separator:"|") } }
enum PetDefaults { static let isEnabled = false }
enum ShareSuggestions { static func didSend(in id: String, app: App) {} }
@MainActor final class App {
    var generation = 1, modelCatalogRevision = 1, settingsRevision = 1, commandsRevision = 1
    var currentSession: String? = "A"
    var pendingDrafts = [String:String](), pendingPrompts = [String:String](), pendingShares = [String:[String]]()
    func bubbleRises() {}
    func showToast(_ message: String) {}
}
@MainActor final class ComposerContext {
    var busyEnter = "steer"
    var provider = "initial"
    func selection(_ model: Session) -> (provider: String, model: String, effort: String?)? { (provider,"test",nil) }
}
@MainActor final class Session {
    var observedTurn: Int? = 5
    var stops = [Int?]()
    func cancel(observed: Int?) async { stops.append(observed) }
    let sessionId = "A"
    var running = false, loaded = true
    var runningSince: Date?, permission: String?, subagentAddress: JSON?, modelCatalog: ComposerContext?
    var delayed = false, gated: CheckedContinuation<Void, Never>?
    var issued = [[JSON]](), steered = [Bool]()
    func keepPreview(_ image: String, for id: String) {}
    func clearDeskPetCompletion() {}
    func prompt(content: [JSON], steer: Bool, requestId: String, observed: Int?, authorize: (() throws -> Void)? = nil) async throws {
        if delayed { await withCheckedContinuation { gated = $0 } }
        try authorize?()
        precondition(observed == (steer ? observedTurn : nil))
        issued.append(content); steered.append(steer)
    }
}
@MainActor @Observable final class Draft {
    @ObservationIgnored var session: Session?
    let voice = VoiceInput(), app = App(), sessionId = "A"
    var executing = false
    var planActive = false
    var teamEnabled: Bool?
    var pending = [PendingSubmission]()
    var bubbleIds = Set<String>()
    var libraryAssets = [UUID:String]()
    func persistDraft() {}
    func recordDeskPetInput() {}
    func errorText(_ e: Error) -> String { "refused" }
    static func content(for items: [DraftAttachment]) throws -> [JSON] { items.map { ["file": .string($0.name)] } }
    init() { text = "" }
    func setQuote(_ value: [String]) { quotes = value }
    func setFiles(_ value: [DraftAttachment]) { attachments = value }
    __DRAFT__
}
enum BotComposer: Equatable { case room(String), bot(String) }
@MainActor final class VoicePress { let id = UUID(); var connected = true }
enum MicrophoneAccess {
    case granted, denied, undecided
    static let state = Self.granted
    static func request() async -> Bool { false }
}
@MainActor final class CallCenter { static let shared = CallCenter(); var active = false }
@MainActor final class Harness {
    let model = Session(), context = ComposerContext(), composer = Draft(), stt = STT(), press = VoicePress()
    var app: App { composer.app }
    var voice: VoiceInput { composer.voice }
    var sheetUp = Sheet()
    struct Sheet { var wrappedValue = false }
    enum Scene { case active, inactive }
    var scenePhase = Scene.active
    var front = true, focused = false, showTray = false, showEditor = false, pickerUp = false
    var microphoneOff = false, showPermissions = false, callSetup = false, voiceSetup = false
    var browsing: String?, confirmingPermission: String?, botComposer: BotComposer?
    var visibleCandidateComposer: ObjectIdentifier?
    private var voiceAttempt: VoiceAttempt?
    func voiceInFront() -> Bool { front }
    private(set) var notices = 0
    func voiceFailed(_ error: Error) { notices += 1 }
    init() {
        composer.session = model; model.modelCatalog = context
        visibleCandidateComposer = ObjectIdentifier(composer)
        voice.mode = true
        voice.makeTranscriber = { [stt] in stt }
    }
    func start() { beginHold(press) }
    func lift(_ cancelled: Bool = false) { releaseHold(press, cancelled) }
    func leave() { cancelHold() }
    func change() { voiceRouteChanged() }
    __HOLD__
}

// Replay the real voice-call lifecycle with synthetic audio completion and
// deterministic Task delivery. Record raw stop requests before the host guard.
__CALL_SIGNAL__
@MainActor final class CallReplay {
    enum Phase { case thinking, speaking, listening }
    enum Notice { case problem(String) }
    struct SpeakableStream { mutating func take(_ text:String) -> String { text } }
    final class IO {
        var output = 0
        func end(reply: Int) {}; func cancel(reply: Int) {}; func cancel() {}; func flush() {}
        func begin() -> Int { 1 }; func say(_ text: String, reply: Int) {}; func setContext(_ text: String) {}
    }
    var session: Session? = Session(), app = App(), levels = IO()
    var synthesizer: IO? = IO(), audio: IO? = IO(), recognizer: IO?, watchdog: IO?
    var armed = true, ended = false, replyMade = false, endReason: String?
    var reply: Int? = 1, replyText = "", sentence = 0, unheard = [Int:Int]()
    var answerTurn: Int?
    var inTurn: Bool { answerTurn != nil }
    var phase = Phase.speaking, farewell = CallFarewell(), speakable = SpeakableStream()
    var jobs = [() async -> Void]()
    func Task(_ job: @escaping () async -> Void) { jobs.append(job) }
    func hangUp() { ended = true }
    func show(_ notice: Notice) {}; func log(_ text: String) {}; func context() -> String { "" }
    init() { session!.running = true }
    __CALL__
    func test(_ scenario: String) async -> [Int?] {
        if scenario != "waiting" { conversation(.turnStarted) }
        if scenario == "replaced" { session!.observedTurn = 17 }
        if scenario == "waiting" || scenario == "interrupt" || scenario == "replaced" {
            interrupt()
        } else {
            endAfterSpeaking()
            if scenario == "late" {
                conversation(.turnEnded(failed: false))
                session!.observedTurn = 17
                conversation(.turnStarted)
            }
            doneSpeaking()
            precondition(ended)
        }
        for job in jobs { await job() }
        return session!.stops
    }
}

@main @MainActor struct Checks {
    static var count = 0
    static func expect(_ ok: Bool, _ label: String) {
        precondition(ok, label)
        count += 1
    }
    static func wait(_ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(ContinuousClock.now < end, "unexpected suspension")
            await Task.yield()
        }
    }
    static func main() async throws {
        for mode in ["waiting","interrupt","goodbye","late","replaced"] {
            let stops = await CallReplay().test(mode)
            expect(stops == (["interrupt","goodbye"].contains(mode) ? [5] : []), "call stop ownership: " + mode)
        }
        let changes: [(String, @MainActor (Harness) -> Void)] = [
            ("new draft", { $0.composer.text = "B" }),
            ("ABA edit", { $0.composer.text = "B"; $0.composer.text = "" }),
            ("quote", { $0.composer.setQuote(["B"]) }),
            ("attachment", { $0.composer.setFiles([DraftAttachment(name:"B.pdf")]) }),
            ("ABA quote", { $0.composer.setQuote(["B"]); $0.composer.setQuote([]) }),
            ("ABA attachment", { $0.composer.setFiles([DraftAttachment()]); $0.composer.setFiles([]) }),
            ("mention", {
                let draft = $0.composer.referenceDraft
                let next = try! draft.selecting(NSRange(location:0,length:0), title:"B", sessionID:"B",
                                                raw:"@[B](dsh-session:IkIi)", at:draft.revision)
                precondition($0.composer.adoptReferenceDraft(next, at:draft.revision, needsReview:false, userEdit:true))
            }),
            ("hidden", { $0.front = false }), ("covered", { $0.press.connected = false }),
            ("sheet", { $0.sheetUp.wrappedValue = true }), ("scene", { $0.scenePhase = .inactive }),
            ("replaced composer", { $0.visibleCandidateComposer = nil }),
            ("selection", { $0.app.currentSession = "B" }), ("bot", { $0.botComposer = .room("B") }),
            ("ABA coverage", { $0.front = false; $0.change(); $0.front = true; $0.change() }),
            ("preset", { $0.app.commandsRevision += 1 }), ("plan", { $0.composer.planActive = true }),
            ("team", { $0.composer.teamEnabled = true }),
            ("engine", { $0.app.generation += 1 }), ("settings", { $0.app.settingsRevision += 1 }),
            ("catalog", { $0.model.modelCatalog = ComposerContext() }),
            ("model", { $0.context.provider = "other" }), ("permission", { $0.model.permission = "other" }),
            ("busy mode", { $0.context.busyEnter = "queue" }), ("sharing", { $0.app.pendingShares["A"] = ["asset"] })
        ]
        let cases = changes.map { _ in Harness() }
        let normal = Harness(), slash = Harness(), after = Harness(), swapped = Harness(), stale = Harness()
        let cancelled = Harness(), armed = Harness(), interrupted = Harness(), bot = Harness(), busy = Harness(), covered = Harness()
        let turn = Harness(), replacement = Harness()
        let all = cases + [normal,slash,after,swapped,stale,cancelled,armed,interrupted,bot,busy,covered,turn,replacement]
        for h in [normal,after,swapped] {
            h.composer.setFiles([DraftAttachment()]); h.composer.setQuote(["original"])
        }
        // Position-bound mentions cannot exist in this empty voice draft.
        // The normal voice input below still contains literal @A and must stay literal.
        after.model.delayed = true; swapped.model.delayed = true
        bot.botComposer = .bot("assistant"); bot.app.currentSession = nil
        busy.model.running = true; replacement.model.running = true
        for h in all { h.start() }
        await wait { all.allSatisfy { $0.voice.holding } }
        try await Task.sleep(for: .milliseconds(650)) // actual minDuration is 600ms
        interrupted.lift(true); armed.voice.track(armed:true); armed.lift()
        turn.model.running = true; turn.change()
        // Both turns are busy. A truncated history can leave both wall-clock start times nil.
        replacement.model.observedTurn = 17; replacement.change()
        covered.press.connected = false; covered.lift()
        await wait { !armed.voice.holding && !interrupted.voice.holding && !covered.voice.holding }
        expect(covered.stt.finishing == nil, "no new recognition when host is already covered")
        expect(armed.stt.finishing == nil && interrupted.stt.finishing == nil, "cancel is not a lift")
        let finishing = all.filter { $0.voice.holding }
        for h in finishing { h.lift() }
        normal.lift()
        await wait { finishing.allSatisfy { $0.stt.finishing != nil } }
        for ((_, change), h) in zip(changes, cases) { change(h) }
        for h in [cancelled, stale] {
            h.leave()
            _ = await h.voice.begin(reachedLimit:{}, failed:{_ in})
        }
        for h in finishing {
            if h === stale { h.stt.finishing!.resume(throwing: CancellationError()) }
            else { h.stt.finishing!.resume(returning: h === slash ? "/clear" : " @A ") }
        }
        await wait { after.model.gated != nil && swapped.model.gated != nil && !normal.model.issued.isEmpty }
        expect(after.composer.isEmpty && after.composer.pending.count == 1, "optimistic transfer")
        after.composer.text = "new input"
        swapped.context.provider = "replacement"
        after.model.gated!.resume(); swapped.model.gated!.resume()
        await wait {
            [after,swapped,slash,turn].allSatisfy { $0.composer.failedDraftCount == 1 }
                && !busy.model.issued.isEmpty && !bot.model.issued.isEmpty
                && cases.allSatisfy { $0.composer.failedDraftCount == 1 }
        }
        for ((label, _), h) in zip(changes, cases) {
            expect(h.model.issued.isEmpty && h.composer.pending.isEmpty, label)
        }
        expect(cases[0].composer.text == "B" && cases[2].composer.quotes == ["B"]
               && cases[3].composer.attachments.first?.name == "B.pdf", "never merge into B")
        cases[1].composer.restoreNextFailedDraft()
        expect(cases[1].composer.text == "@A" && cases[1].composer.attachments.isEmpty, "explicit local recovery")
        expect(normal.model.issued == [[["file":"A.pdf"],["type":"text","text":"original|@A"]]], "one send; no implicit @ expansion")
        let side = Harness()
        let vacant = side.composer.referenceDraft
        let bound = try vacant.selecting(NSRange(location:0,length:0), title:"A", sessionID:"A",
                                         raw:"@[A](dsh-session:IkEi)", at:vacant.revision)
        precondition(side.composer.adoptReferenceDraft(bound, at:vacant.revision, needsReview:false, userEdit:false))
        side.composer.send(prompt:"@A")
        await wait { !side.model.issued.isEmpty }
        expect(side.model.issued == [[["type":"text","text":"@A"]]]
               && side.composer.referenceDraft.spans.count == 1,
               "detached send must neither expand nor clear the active bound mention")
        expect(busy.model.steered == [true] && bot.model.issued.count == 1, "valid busy and private Bot routes")
        expect(slash.model.issued.isEmpty, "no implicit command execution")
        expect(turn.model.issued.isEmpty && turn.composer.failedDraftCount == 1, "state changed during recording: retain only")
        expect(replacement.model.issued.isEmpty && replacement.composer.failedDraftCount == 1,
               "a later busy turn must not receive a hold begun in the previous turn")
        for h in [cancelled,stale] {
            expect(h.voice.holding && h.model.issued.isEmpty && h.composer.failedDraftCount == 0, "old finish lost ownership")
        }
        expect(after.composer.text == "new input" && after.model.issued.isEmpty, "last gate preserves new input")
        after.composer.text = ""
        for h in [after,swapped] {
            h.composer.restoreNextFailedDraft()
            expect(h.model.issued.isEmpty && h.composer.text == "@A" && h.composer.quotes == ["original"]
                   && h.composer.attachments.first?.name == "A.pdf", "original bundle recovered")
        }
        let retiredVoice = VoiceInput()
        weak var retired: STT?
        do {
            let recognizer = STT()
            retired = recognizer
            retiredVoice.makeTranscriber = { recognizer }
            _ = await retiredVoice.begin(reachedLimit:{}, failed:{_ in})
            retiredVoice.cancel()
            retiredVoice.makeTranscriber = { nil }
        }
        await wait { retired == nil }
        expect(retired == nil, "retained callbacks do not retain the recognizer")
        let early = Harness()
        early.start(); early.lift()
        let slow = Harness()
        slow.stt.slowStart = true
        slow.start()
        await wait { slow.stt.starting != nil }
        let oldFailed = slow.stt.failed, oldPartial = slow.stt.partial
        slow.leave()
        slow.stt.slowStart = false
        _ = await slow.voice.begin(reachedLimit:{}, failed:{_ in})
        oldPartial?("stale"); oldFailed?(CancellationError())
        slow.stt.starting!.resume(throwing: CancellationError())
        let volc = VolcTranscriber(credential: VolcCredential())
        let opening = Task { try await volc.start(partial:{_ in}, level:{_ in}, failed:{_ in}) }
        await wait { MicCapture.starting != nil }
        volc.cancel(); MicCapture.starting!.resume()
        _ = await opening.result
        for provider: SpeechTranscriber in [DeepSeekTranscriber(), VolcTranscriber(credential: VolcCredential())] {
            MicCapture.stopping = nil; MicCapture.blockStop = true
            let result = Task { try await provider.finish() }
            await wait { MicCapture.stopping != nil }
            provider.cancel(); MicCapture.stopping!.resume(returning:Data())
            _ = await result.result
        }
        expect(!early.voice.holding && slow.voice.holding && slow.voice.transcript.isEmpty, "late start and early lift")
        expect(slow.notices == 0, "stale recognizer does not show an error on a new hold")
        expect(DeepSeekSpeech.uploads == 0 && VolcStream.opens == 0 && VolcStream.sends == 0, "no new I/O after cancellation")
        print("voice handoff: \(count) checks passed (synthetic; no audio, provider or UIKit)")
    }
}
"""
draft = "\n".join([
    section(model, "    @ObservationIgnored private(set) var voiceDraftRevision:", "    private(set) var kuroCatStroke"),
    section(model, "    private(set) var quotes:", "    /// The library photo"),
    section(model, "    private struct FailedDraft", "    @ObservationIgnored private var uploadTasks"),
    section(model, "    var uploadsPending:", "    /// Nothing the main"),
    "    static " + method(model, "retryableAttachments"),
    "    private static " + method(model, "invalidatingReceipt"),
    *(method(model, name) for name in ("submitVoice", "send", "sendMessage", "restoreFailed", "restoreNextFailedDraft", "retire")),
])
sources = [
    section((ios / "Models/DeepSeekSpeech.swift").read_text(), "@MainActor\nfinal class DeepSeekTranscriber:", "/// Which service hold"),
    section((ios / "Models/VolcSpeech.swift").read_text(), "@MainActor\nfinal class VolcTranscriber:", "/// One recognition session"),
]
fixture = (fixture.replace("__PROVIDERS__", "\n".join(sources))
           .replace("__PENDING__", section(model, "struct PendingSubmission:", "/// One attachment"))
           .replace("__DRAFT__", draft)
           .replace("__CALL_SIGNAL__", section(call, "enum CallSignal {", "/// The voices"))
           .replace("__CALL__", "\n".join(method(call, name) for name in (
               "conversation","endAfterSpeaking","doneSpeaking","hangUpAfterGoodbye",
               "cancelAnswer","interrupt","stopSpeaking")))
           .replace("__HOLD__", section(view, "    private struct VoiceRoute:", "    private func stopButton")))
with tempfile.TemporaryDirectory(prefix="voice-handoff-") as tmp:
    path = Path(tmp) / "Replay.swift"
    path.write_text(fixture)
    output = path.with_suffix("")
    subprocess.run([*(sys.argv[1:] or ["xcrun", "swiftc"]), "-module-cache-path", str(Path(tmp) / "modules"),
                    "-parse-as-library", str(ios / "Core/JSON.swift"),
                    *(str(ios / "Models" / f) for f in ("VoiceInput.swift", "SessionMentionDraft.swift", "DraftReferenceRecord.swift")),
                    str(ios / "Call/CallFarewell.swift"), str(path), "-o", str(output)], check=True)
    subprocess.run([str(output)], check=True, timeout=30)
