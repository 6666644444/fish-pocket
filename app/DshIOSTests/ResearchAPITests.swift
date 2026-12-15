import XCTest
@testable import DshIOS

/// Deep research's wire format (Learning/ResearchViews.swift), against replies shaped like
/// engine/plugins/learning/store.mjs sends. No engine runs here.
final class ResearchAPITests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    private let running = #"{"ok":true,"result":{"id":2,"sessionId":"s","topic":"算盘的历史","depth":"standard","sources":["web","kb"],"language":null,"target":{"provider":"deepseek","model":"deepseek-chat"},"status":"running","phase":"researching","progress":"researching 2/4: 起源","cancelRequested":false,"callsUsed":17,"blocks":4,"blocksDone":1,"citations":9,"error":null,"report":null,"createdAt":1,"updatedAt":2}}"#

    func testDecodesARunningJob() throws {
        let job = try LearningAPI.decode(ResearchJob.self, data: data(running), status: 200)
        XCTAssertTrue(job.isActive)
        XCTAssertFalse(job.canResume)
        XCTAssertEqual(job.sources, ["web", "kb"])
        XCTAssertNil(job.report)
        XCTAssertFalse(ResearchText.status(job).isEmpty)
    }

    func testDecodesAListWithoutReportsAndAPausedJob() throws {
        let list = #"{"ok":true,"result":[{"id":3,"sessionId":null,"topic":"t","depth":"quick","sources":["kb"],"language":null,"target":null,"status":"paused","phase":"writing","progress":"","cancelRequested":false,"callsUsed":20,"blocks":2,"blocksDone":2,"citations":4,"error":null,"createdAt":1,"updatedAt":2}]}"#
        let jobs = try LearningAPI.decode([ResearchJob].self, data: data(list), status: 200)
        XCTAssertEqual(jobs.first?.canResume, true)
        XCTAssertNil(jobs.first?.sessionId)
    }

    func testDecodesClaimsAndStartReplies() throws {
        let claims = #"{"ok":true,"result":[{"key":"verify:1:claim:1","claim":"x","status":"conflicting","note":"n","citations":["CIT-a"]}]}"#
        let decoded = try LearningAPI.decode([ResearchClaim].self, data: data(claims), status: 200)
        XCTAssertEqual(decoded.first?.status, "conflicting")
        XCTAssertNotEqual(ResearchText.claim("conflicting"), ResearchText.claim("corroborated"))
        let started = try LearningAPI.decode(ResearchStarted.self, data: data(#"{"ok":true,"result":{"started":false,"reason":"done","job":{}}}"#), status: 200)
        XCTAssertFalse(started.started)
        XCTAssertEqual(started.reason, "done")
    }

    func testReportMarkdownKeepsTextAndLinks() {
        let rendered = ResearchJobPage.markdown("# T\n\nFact [1].\n\n1. A — https://example.com")
        XCTAssertTrue(String(rendered.characters).contains("Fact [1]."))
        XCTAssertTrue(String(rendered.characters).contains("https://example.com"))
    }

    func testSettingsDecodeWithAndWithoutResearchWeb() throws {
        let all = try LearningAPI.decode(LearningSettings.self, data: data(#"{"ok":true,"result":{"injectMemories":true,"appleEmbedding":true,"researchWeb":false}}"#), status: 200)
        XCTAssertEqual(all.researchWeb, false)
        let old = try LearningAPI.decode(LearningSettings.self, data: data(#"{"ok":true,"result":{"injectMemories":true}}"#), status: 200)
        XCTAssertNil(old.researchWeb)
    }

    func testResearchDraftRejectsStaleProbesAfterChangingRouteAndBack() throws {
        var draft = ResearchProfileProbes(models: ["saved"])
        let oldList = try XCTUnwrap(draft.beginListing())
        let oldTest = try XCTUnwrap(draft.beginTesting())
        draft.routeChanged()
        draft.routeChanged()
        XCTAssertTrue(draft.models.isEmpty)
        let newList = try XCTUnwrap(draft.beginListing())
        let newTest = try XCTUnwrap(draft.beginTesting())
        XCTAssertFalse(draft.finishListing(oldList, models: ["wrong"]))
        draft.finishTesting(oldTest, ok: true, text: "wrong")
        XCTAssertTrue(draft.fetchingModels)
        XCTAssertTrue(draft.testing)
        XCTAssertNil(draft.testStatus)
        XCTAssertTrue(draft.models.isEmpty)
        XCTAssertTrue(draft.finishListing(newList, models: ["fresh"]))
        draft.finishTesting(newTest, ok: true, text: "current")
        XCTAssertFalse(draft.finishListing(oldList, error: "late"))
        draft.finishTesting(oldTest, ok: false, text: "late")
        XCTAssertEqual(draft.models, ["fresh"])
        XCTAssertNil(draft.fetchError)
        XCTAssertEqual(draft.testStatus?.text, "current")
    }

    func testResearchDraftModelChangeKeepsTheCatalogButInvalidatesConnectionOnly() throws {
        var draft = ResearchProfileProbes(models: ["saved"])
        let list = try XCTUnwrap(draft.beginListing())
        let connection = try XCTUnwrap(draft.beginTesting())
        XCTAssertNil(draft.beginListing())
        XCTAssertNil(draft.beginTesting())
        draft.modelChanged()
        draft.finishTesting(connection, ok: true, text: "old model")
        XCTAssertNil(draft.testStatus)
        XCTAssertTrue(draft.finishListing(list, models: ["fresh"]))
        XCTAssertEqual(draft.models, ["fresh"])
        let retry = try XCTUnwrap(draft.beginTesting())
        draft.finishTesting(retry, ok: false, text: "current error")
        XCTAssertEqual(draft.testStatus?.ok, false)
        draft.routeChanged()
        XCTAssertNil(draft.testStatus)
        XCTAssertTrue(draft.models.isEmpty)
    }

    func testDecodesResearchConfigAndModels() throws {
        let raw = #"{"ok":true,"result":{"modelMode":"custom","appProvider":null,"activeProfileId":"eazy","profiles":[{"id":"eazy","name":"中转站","api":"openai-completions","baseURL":"https://relay.example/v1","model":"deepseek-v4.1-flash-1017","models":["deepseek-v4-pro","deepseek-v4.1-flash-1017"],"hasKey":true}],"searchMode":"bocha","searchKeys":{"bocha":true,"tavily":false,"brave":false,"exa":false}}}"#
        let cfg = try LearningAPI.decode(ResearchConfig.self, data: data(raw), status: 200)
        XCTAssertEqual(cfg.modelMode, "custom")
        XCTAssertEqual(cfg.activeProfile?.id, "eazy")
        XCTAssertEqual(cfg.activeProfile?.hasKey, true)
        XCTAssertNil(cfg.activeProfile?.requiresKeyConfirmation)
        let unbound = raw.replacingOccurrences(of: #""hasKey":true"#, with: #""hasKey":false,"requiresKeyConfirmation":true"#)
        let restored = try LearningAPI.decode(ResearchConfig.self, data: data(unbound), status: 200)
        XCTAssertEqual(restored.activeProfile?.requiresKeyConfirmation, true)
        XCTAssertEqual(restored.activeProfile?.hasKey, false)
        XCTAssertEqual(restored.activeProfile?.baseURL, cfg.activeProfile?.baseURL)
        XCTAssertEqual(cfg.searchMode, "bocha")
        XCTAssertEqual(cfg.searchKeys["bocha"], true)
        XCTAssertTrue(ResearchText.modelSummary(cfg).contains("deepseek-v4.1-flash-1017"))

        let models = try LearningAPI.decode(ResearchModelsReply.self, data: data(#"{"ok":true,"result":{"models":["m1","m2"],"endpoint":"https://relay.example/v1/models"}}"#), status: 200)
        XCTAssertEqual(models.models, ["m1", "m2"])

        let ping = try LearningAPI.decode(ResearchTestReply.self, data: data(#"{"ok":true,"result":{"ok":true,"latencyMs":320,"reply":"OK"}}"#), status: 200)
        XCTAssertTrue(ping.ok)
        XCTAssertEqual(ping.latencyMs, 320)
    }

    func testDecodesModeClarificationAndUsageSummary() throws {
        let raw = #"{"ok":true,"result":{"id":9,"sessionId":"s","topic":"春考对比","depth":"standard","mode":"comparison","sources":["web"],"status":"paused","phase":"clarification","progress":"waiting for clarification","cancelRequested":false,"callsUsed":1,"blocks":0,"blocksDone":0,"citations":0,"error":null,"awaitingClarification":true,"clarification":{"questions":["哪个省份？","对比哪两所学校？"]},"usage":{"calls":5,"inputTokens":12000,"outputTokens":3200,"cacheReadTokens":4000,"cacheWriteTokens":0,"estimatedCostCny":0.0436,"estimated":false},"report":null,"createdAt":1,"updatedAt":2}}"#
        let job = try LearningAPI.decode(ResearchJob.self, data: data(raw), status: 200)
        XCTAssertEqual(job.mode, "comparison")
        XCTAssertEqual(job.awaitingClarification, true)
        XCTAssertFalse(job.canResume)
        XCTAssertEqual(job.clarification?.questions.count, 2)
        XCTAssertEqual(job.usage?.inputTokens, 12000)
        XCTAssertEqual(ResearchText.reportMode(job.mode), "横向对比")
        XCTAssertEqual(ResearchText.status(job), "等待补充说明")
        XCTAssertTrue(ResearchText.usageSummary(job.usage!).contains("¥0.0436"))
    }
}
