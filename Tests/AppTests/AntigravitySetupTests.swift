import XCTest
import Providers
@testable import SkySteerApp

final class AntigravitySetupTests: XCTestCase {
    func testAntigravityOptIn() throws {
        XCTAssertEqual(ProviderDraft().provider, .openAI)
        var draft = ProviderDraft(provider: "antigravity", model: nil, effort: nil)
        draft.plan = true
        draft.connected = true
        draft.geminiModel = "g"
        draft.geminiThinking = "medium"
        let config = try draft.config(environment: [:]).get()
        XCTAssertEqual(config.provider, .antigravity)
        XCTAssertEqual(config.model, "g")
        XCTAssertEqual(config.geminiThinking, "medium")
        XCTAssertNil(config.apiKey)
        XCTAssertNil(draft.resolvedKey(environment: [:]))
        XCTAssertTrue(config.provider.supportsVoice)
        XCTAssertFalse(config.provider.supportsWarmUp)
        XCTAssertFalse(config.provider.usesWebSocket)
        XCTAssertTrue(config.usesSubscription)
        XCTAssertTrue(config.provider.supportsPreviews)
        XCTAssertTrue(draft.offersLiveMode)
        XCTAssertEqual(config.coordinates, .thousandths)
        draft.provider = .openAI
        XCTAssertEqual(draft.resolvedKey(environment: [:]), PlanAccess.reference)
        XCTAssertTrue(draft.offersLiveMode)
        draft.plan = false
        XCTAssertFalse(draft.offersLiveMode, "an API key stays with standard timing")
    }
}
