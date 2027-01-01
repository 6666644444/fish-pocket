import XCTest
@testable import DshIOS

final class SpeechFailureTests: XCTestCase {
    @MainActor
    func testOnlyAccountAndConfigurationProblemsOfferSettings() {
        for problem: Error in [VoiceInput.NotConfigured(), VoiceError.rejected, VoiceError.noQuota,
                               DeepSeekSpeechError.noCredential, DeepSeekSpeechError.accountRefused,
                               DeepSeekSpeechError.noBalance, VoiceError.fishPocketSignedOut, CallError.customVoiceMismatch] {
            XCTAssertEqual(SpeechFailure(problem).action, .settings)
        }
        XCTAssertEqual(SpeechFailure(VoiceError.microphoneDenied).action, .microphone)
        for problem: Error in [VoiceError.timedOut, VoiceError.busy, DeepSeekSpeechError.tooLong,
                               CallError.noAnswer, URLError(.networkConnectionLost)] {
            XCTAssertEqual(SpeechFailure(problem).action, .retry)
        }
    }

    @MainActor
    func testUntrustedBodiesAreNotPartOfTheNotice() {
        let detail = "private-provider-message"
        for problem: Error in [VoiceError.server(code: 401, message: detail), VoiceError.network(detail),
                               DeepSeekSpeechError.network(detail), DeepSeekSpeechError.server(status: 500, message: detail),
                               CallError.synthesis(code: 403, message: detail), CallError.microphone(detail),
                               NSError(domain: "test", code: 9, userInfo: [NSLocalizedDescriptionKey: detail])] {
            let notice = SpeechFailure(problem)
            XCTAssertFalse(notice.message.contains(detail))
            XCTAssertFalse(notice.message.isEmpty)
            XCTAssertEqual(notice.action, .retry)
        }
    }
}
