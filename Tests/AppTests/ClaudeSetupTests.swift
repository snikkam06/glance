import LiveBrain
import Providers
import XCTest
@testable import SkySteerApp

final class ClaudeSetupTests: XCTestCase {
    func testClaudeIsOptInAndNeverTakesAKey() throws {
        XCTAssertEqual(ProviderDraft().provider, .openAI)
        var draft = ProviderDraft(provider: "claude", model: nil, effort: nil)
        XCTAssertThrowsError(try draft.config(environment: [:]).get(), "no model yet")
        (draft.plan, draft.connected, draft.key) = (true, true, "not-a-key")
        (draft.claudeModel, draft.claudeEffort) = ("sonnet", "low")
        let config = try draft.config(environment: ["ANTHROPIC_API_KEY": "not-a-key", "OPENAI_API_KEY": "not-a-key"]).get()
        try config.validate()
        XCTAssertEqual(config.provider, .claude)
        XCTAssertEqual([config.model, config.thinking], ["sonnet", "low"])
        XCTAssertNil(config.apiKey)
        XCTAssertNil(draft.resolvedKey(environment: ["OPENAI_API_KEY": "not-a-key"]))
        XCTAssertEqual(config.coordinates, .pixels)
        XCTAssertTrue(config.usesSubscription && config.provider.supportsVoice && config.provider.supportsPreviews && draft.offersLiveMode)
        XCTAssertFalse(config.provider.supportsWarmUp || config.provider.usesWebSocket || config.provider.requiresKey)
        XCTAssertEqual(draft.service, "Claude")
        XCTAssertEqual(draft.provider.company, "Anthropic")
        draft.provider = .openAI
        XCTAssertEqual(draft.resolvedKey(environment: [:]), PlanAccess.reference, "the ChatGPT choice is kept")
    }
}
