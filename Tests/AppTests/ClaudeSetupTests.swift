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

/// Claude with an API key, which stands beside the plan and never takes over from it.
@MainActor final class ClaudeKeySetupTests: XCTestCase {
    private func keyed(_ backend: FakeBackend) -> AppModel {
        let model = AppModel(backend: backend)
        var draft = model.draft
        (draft.provider, draft.claudeKeyed) = (.claude, true)
        model.draft = draft
        return model
    }

    func testAKeyIsUsedOnlyWhenChosen() throws {
        let environment = ["ANTHROPIC_API_KEY": "env-key", "OPENAI_API_KEY": "openai-env-key"]
        var draft = ProviderDraft(provider: "claude", model: nil, effort: nil)
        (draft.claudeModel, draft.claudeKey, draft.key) = ("sonnet", "typed-key", "openai-key")
        XCTAssertEqual(try draft.config(environment: environment).get().provider, .claude, "a key alone changes nothing")
        XCTAssertNil(draft.resolvedKey(environment: environment))
        draft.claudeKeyed = true
        let config = try draft.config(environment: environment).get()
        try config.validate()
        XCTAssertEqual(config.provider, .claudeAPI)
        XCTAssertEqual([config.model, config.thinking, config.apiKey], ["claude-opus-5-6", "low", "typed-key"])
        XCTAssertFalse(config.usesSubscription, "billed apart from any plan")
        XCTAssertTrue(config.offersLiveMode && draft.offersLiveMode, "works like the plan")
        XCTAssertFalse(config.provider.supportsWarmUp || config.provider.usesWebSocket || config.provider.usesAgentCLI)
        XCTAssertEqual(draft.destinationAddress, "api.anthropic.com")
        XCTAssertFalse("\(config)".contains("typed-key"))
        draft.claudeKey = " "
        XCTAssertEqual(draft.resolvedKey(environment: environment), "env-key")
        XCTAssertEqual(draft.config(environment: ["OPENAI_API_KEY": "openai-env-key"]), .failure(.missingClaudeKey))
        draft.provider = .openAI
        XCTAssertEqual(draft.resolvedKey(environment: environment), "openai-key")
    }

    func testEachCompanyHasItsOwnSavedKey() async {
        let backend = FakeBackend()
        backend.keychain = "openai-key"
        let model = keyed(backend)
        XCTAssertEqual(model.draft.claudeKey, "", "the OpenAI key is not offered to Anthropic")
        // The default billing for OpenAI must not keep a Claude key from being saved.
        model.draft.plan = true
        model.draft.claudeKey = " claude-key "
        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertEqual([backend.keychain, backend.claudeKeychain], ["openai-key", "claude-key"])
        XCTAssertEqual(keyed(backend).draft.claudeKey, "claude-key", "it comes back when chosen again")
        model.forgetKey()
        XCTAssertNil(backend.claudeKeychain)
        XCTAssertEqual(model.draft.claudeKey, "")
        XCTAssertEqual(backend.keychain, "openai-key")
    }

    func testAFailedOrEnvironmentKeyIsNotSaved() async {
        let backend = FakeBackend(environment: ["ANTHROPIC_API_KEY": "env-key"])
        let model = keyed(backend)
        await model.verifyModel()
        XCTAssertEqual(model.vision, .passed)
        XCTAssertNil(backend.claudeKeychain)
        backend.visionError = URLError(.userAuthenticationRequired)
        model.draft.claudeKey = "mistyped-key"
        await model.verifyModel()
        XCTAssertNil(backend.claudeKeychain)
    }

    func testThePlanReadsNoKey() {
        let backend = FakeBackend()
        backend.claudeKeychain = "claude-key"
        let model = AppModel(backend: backend)
        model.draft.provider = .claude
        XCTAssertEqual(backend.keyReads, 0)
        XCTAssertEqual(model.draft.claudeKey, "")
    }
}
