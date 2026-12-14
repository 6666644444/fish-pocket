// macOS-only screenshot evidence. OCR is a content gate, not a layout or image-quality score.
import Foundation
import Vision

func normalized(_ text: String) -> String {
    String(text.precomposedStringWithCanonicalMapping.filter { $0.isLetter || $0.isNumber })
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { exit(2) }
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
// The hosted macOS runner may not expose a supported GPU/Neural Engine to Vision.
request.usesCPUOnly = true
// The screenshot is mostly simplified Chinese; English is useful for the code example.
request.recognitionLanguages = ["zh-Hans", "en-US"]
request.usesLanguageCorrection = true
do {
    try VNImageRequestHandler(url: URL(fileURLWithPath: args[0])).perform([request])
    let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    // Match each phrase on screen, allowing Vision to split one line into several regions.
    let page = normalized(recognized.joined())
    let missing = args.dropFirst().filter { !page.contains(normalized($0)) }
    if !missing.isEmpty {
        print("Missing screenshot text: \(missing.joined(separator: ", "))")
        exit(1)
    }
    print("Visible screenshot text: \(args.dropFirst().joined(separator: ", "))")
} catch {
    let ns = error as NSError
    print("Screenshot OCR unavailable: \(ns.domain) code \(ns.code): \(error.localizedDescription)")
    exit(2)
}
