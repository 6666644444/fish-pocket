import Foundation

// Exercise the local, offline failure mapping with the upstream #717 fixtures.

@main
enum ImageGenFailureTests {
    struct Sample: Decodable { let cause: String, message: String }

    static func main() throws {
        var failures = 0
        func expect(_ ok: Bool, _ what: String) {
            if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what)") }
        }
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(fileURLWithPath: "engine/test/fixtures/image-gen-failures.json")))
        for sample in samples {
            let cause = ImageGenFailure(message: sample.message)
            expect(cause.rawValue == sample.cause, "\(sample.cause): \(sample.message.prefix(60)) (\(cause.rawValue))")
        }
        let seen = Set(samples.map(\.cause))
        expect(ImageGenFailure.allCases.allSatisfy { seen.contains($0.rawValue) }, "every cause has a sample")
        expect(!ImageGenFailure.moderation.elsewhereHelps, "a refused picture is not sent elsewhere")
        if failures > 0 { exit(1) }
    }
}
