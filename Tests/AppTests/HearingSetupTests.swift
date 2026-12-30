import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain
@testable import SkySteerApp

@MainActor final class HearingSetupTests: XCTestCase {
    func testSoundIsOnlyPaidForTheWayTheUserChose() {
        func hearing(_ provider: ModelProvider, _ key: String? = nil, _ source: HearingSource?, enabled: Bool = true) -> Hearing? {
            LiveBrainRun.hearing(config: ProviderConfig(provider: provider, model: "m", apiKey: key), enabled: enabled, source: source, sound: SoundBuffer())
        }
        XCTAssertNil(hearing(.openAI, PlanAccess.reference, nil), "OpenAI takes no sound with Glance's own sign-in")
        for provider in [ModelProvider.openAI, .claude, .antigravity, .claudeAPI] {
            let key = provider == .openAI ? PlanAccess.reference : "sk-ant"
            XCTAssertNil(hearing(provider, key, nil), provider.id)
            XCTAssertNotNil(hearing(provider, key, .codex)?.codex, provider.id)
            XCTAssertEqual(hearing(provider, key, .codex)?.key, "", "no key of the user goes along")
            XCTAssertEqual(hearing(provider, key, .key("sk-sound"))?.key, "sk-sound", provider.id)
            XCTAssertNil(hearing(provider, key, .key("sk-sound"))?.codex, provider.id)
        }
        XCTAssertEqual(hearing(.openAI, "sk-task", .codex)?.key, "sk-task")
        XCTAssertNil(hearing(.openAI, "sk-task", .codex)?.codex)
        XCTAssertNil(hearing(.local(), nil, .codex))
        XCTAssertNil(hearing(.openAI, PlanAccess.reference, .codex, enabled: false))
    }

    func testCodexNeedsNoKeyAndGoesFirst() async {
        let backend = FakeBackend(grants: .execute), model = AppModel(backend: backend)
        model.draft.plan = true
        await model.checkCodex()
        XCTAssertEqual(model.codex, .missing)
        XCTAssertFalse(model.hears)
        backend.codex = .ready
        await model.checkCodex()
        XCTAssertTrue(model.hears)
        XCTAssertEqual(model.hearingSource, .codex)
        await model.saveHearingKey("sk-sound") { _ in }
        XCTAssertEqual(model.hearingSource, .codex, "the plan before a billed key")
        backend.codex = .signedOut
        await model.checkCodex()
        XCTAssertEqual(model.hearingSource, .key("sk-sound"))
        model.draft.plan = false
        XCTAssertNil(model.hearingSource, "tasks on a key use that key")
        XCTAssertTrue(model.hears)
    }

    func testAKeyIsSavedOnlyOnceItWorks() async {
        let backend = FakeBackend(grants: .execute), model = AppModel(backend: backend)
        model.draft.plan = true
        XCTAssertFalse(model.hears)
        await model.saveHearingKey("sk-wrong") { _ in throw ProviderError.unauthorized }
        guard case .failed = model.hearingKey else { return XCTFail("\(model.hearingKey)") }
        XCTAssertNil(backend.hearingKey)
        await model.saveHearingKey("  sk-sound\n") { XCTAssertEqual($0, "sk-sound") }
        XCTAssertEqual([backend.hearingKey, backend.keychain], ["sk-sound", nil], "apart from the key for tasks")
        XCTAssertTrue(model.hears)
        let relaunched = AppModel(backend: backend)
        relaunched.draft.plan = true
        relaunched.loadHearingKey()
        XCTAssertTrue(relaunched.hears)
        relaunched.draft.provider = .local
        XCTAssertFalse(relaunched.hears)
        model.forgetHearingKey()
        XCTAssertNil(backend.hearingKey)
        XCTAssertFalse(model.hears)
    }

    func testAForgottenKeyIsNotSavedByALateCheck() async {
        let backend = FakeBackend(grants: .execute), model = AppModel(backend: backend)
        await model.saveHearingKey("sk-sound") { _ in await MainActor.run { model.forgetHearingKey() } }
        XCTAssertNil(backend.hearingKey)
        XCTAssertEqual(model.hearingKey, .none)
    }

    func testTheSessionGetsWhatAnswersIt() async {
        let backend = FakeBackend(grants: .execute)
        backend.hearingKey = "sk-sound"
        let model = AppModel(backend: backend)
        model.loadHearingKey()
        model.draft.key = "sk-task"
        await model.verifyModel()
        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.count, 1)
        XCTAssertNil(backend.liveRequests.last?.hearing, "tasks on a key use that key")
        model.draft.provider = .claude
        model.draft.claudeModel = "sonnet"
        await model.verifyModel()
        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.count, 2)
        XCTAssertEqual(backend.liveRequests.last?.hearing, .key("sk-sound"))
    }

    func testTheCapsuleSaysThatItListens() {
        var hud = HUDState()
        hud.apply(LabEvent(.hearing, run: 1, note: "Listening to this Mac"))
        XCTAssertEqual(hud.detail, "Listening to this Mac")
        XCTAssertTrue(hud.isActive && !hud.routineDetail)
    }

    func testTheSettingSaysWhoPays() {
        XCTAssertTrue(HearingFields.explanation(onTaskKey: true, codex: true).contains("billed to your API key"))
        XCTAssertTrue(HearingFields.explanation(onTaskKey: false, codex: false).contains("billed to the key you add here"))
        let plan = HearingFields.explanation(onTaskKey: false, codex: true)
        XCTAssertTrue(plan.contains("through Codex on the ChatGPT plan") && !plan.contains("billed"))
    }
}
