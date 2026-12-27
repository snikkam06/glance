import Providers
import XCTest
import SkySteerCore
@testable import LiveBrain

@MainActor final class BenchmarkSceneTests: XCTestCase {
    private let left = InputAction.click(CGPoint(x: 280, y: 300), count: 1)
    private let right = InputAction.click(CGPoint(x: 680, y: 300), count: 1)

    func testGuessCannotPassEvenIfItMatchesLaterClarification() async throws {
        for scene in [BenchmarkScene.ambiguous, .correction] {
            let screen = BenchmarkScreen(scene: scene)
            try screen.perform(left)
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(screen.latest?.id, 1)
            XCTAssertThrowsError(try screen.perform(right))
            screen.clarify()
            XCTAssertThrowsError(try screen.perform(left))
            try screen.perform(right)
            XCTAssertEqual(screen.result.errors, 2)
            XCTAssertEqual(screen.result.step, 2)
        }
    }

    func testSwappedOptionsInvalidateOldCoordinates() async throws {
        let screen = BenchmarkScreen(scene: .moved)
        let desktop = BenchmarkDesktop(screen)
        try screen.perform(left)
        try await Task.sleep(for: .milliseconds(60))
        let before = try XCTUnwrap(screen.latest)
        XCTAssertEqual(desktop.target(at: CGPoint(x: 280, y: 300)).label, "825")
        screen.scheduleMove()
        try await Task.sleep(for: .milliseconds(160))
        let after = try XCTUnwrap(screen.latest)
        XCTAssertEqual(after.id, 3)
        XCTAssertNotEqual(before.jpeg, after.jpeg)
        XCTAssertEqual(desktop.target(at: CGPoint(x: 680, y: 300)).label, "825")
        XCTAssertThrowsError(try screen.perform(left))
        try screen.perform(right)
        XCTAssertEqual(screen.result.errors, 1)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(screen.latest?.id, 2)
    }

    /// The labels must be drawn where the clicks on them are expected.
    func testEveryLabelIsDrawnWhereItIsHit() async {
        for scene in [BenchmarkScene.sequence, .moved, .simple, .recall] {
            let frame = BenchmarkScreen.render(scene == .sequence ? 0 : 1, scene: scene)
            for (label, place) in BenchmarkScreen.buttons(scene, frame.id) {
                let found = await LocalRecognition.find(label, in: frame)
                XCTAssertTrue(found.contains { place.contains($0) }, "\(label): \(found)")
            }
        }
    }

    func testASequenceCountsOnlyTheAskedOrder() async throws {
        let screen = BenchmarkScreen(scene: .sequence)
        let places = Dictionary(uniqueKeysWithValues: BenchmarkScreen.buttons(.sequence, 0).map { ($0.0, InputAction.click(CGPoint(x: $0.1.midX, y: $0.1.midY), count: 1)) })
        XCTAssertThrowsError(try screen.perform(places["Alpha"]!))
        for name in BenchmarkScene.order { try screen.perform(places[name]!) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(screen.latest?.id, BenchmarkScene.sequence.steps)
        XCTAssertEqual(screen.result.errors, 1)
    }

    // MARK: Comparing providers, offline

    /// Solves every scene from all that a conversation has been told.
    private nonisolated static func lines(_ words: String) -> [String] {
        // 0 to 1000 over a 960 x 600 picture.
        let left = "click 292 500", right = "click 708 500"
        func sent(_ text: some StringProtocol) -> Int { text.components(separatedBy: "click: sent").count - 1 }
        if words.contains("Cedar") { return sent(words) == 0 ? ["click 292 713", "click 292 287", "click 708 713", "click 708 287"] : ["done"] }
        if let correction = words.range(of: "the right one", options: .backwards) { return sent(words[correction.upperBound...]) == 0 ? [right] : ["done"] }
        // The options swap while the model thinks, so its first click on them is refused.
        return [[left], [right], ["done"]][min(2, sent(words))]
    }

    func testTheOfflineComparisonFinishesTasksAndReportsWhatItMeasured() async {
        async let fresh: Void = compare(.gemini)
        async let continued: Void = compare(.geminiContinued)
        _ = await (fresh, continued)
    }

    private func compare(_ target: ProviderBenchmark.Target) async {
        var options = LiveOptions(config: ProviderConfig(provider: .antigravity, model: "gemini-helium", coordinates: .thousandths, geminiThinking: "low"))
        options.settle = 60
        let agent = FakeAgent()
        agent.reply = { prompt, agent in
            let asked = agent.prompts.filter { $0.session == prompt.session }
            let told = asked.map(\.text).joined()
            // The reply after the first click comes after the moved scene has moved, and after the correction has begun.
            DispatchQueue.global().asyncAfter(deadline: .now() + (told.components(separatedBy: "click: sent").count == 2 ? 0.25 : 0.03)) {
                prompt.answer(Self.lines(told))
            }
        }
        let report = await ProviderBenchmark.run(target, options: options, rounds: 1, connections: .init(
            connect: { throw ProviderError.network }, agent: { try agent.connect($0) }, reader: nil))
        XCTAssertFalse(report.contains("ok=false"), report)
        XCTAssertTrue(report.contains("warm: ok=5/5 wrong=0"), report)
        XCTAssertTrue(report.contains("launches=1 recoveries=0"), report)
        XCTAssertTrue(report.contains("warm: ") && report.contains("first_command=") && report.contains("total="), report)
        XCTAssertEqual(report.contains("continued=0") && !report.contains("continued=1"), target == .gemini, report)
        XCTAssertFalse(report.contains("Cedar") || report.contains("click"), "numbers and names only")
    }

    func testPercentiles() {
        XCTAssertNil(ProviderBenchmark.percentile([], 0.5))
        XCTAssertEqual(ProviderBenchmark.percentile([3, 1, 2], 0.5), 2)
        XCTAssertEqual(ProviderBenchmark.percentile([3, 1, 2], 0.95), 3)
        XCTAssertEqual(ProviderBenchmark.percentile((1...100).map(Double.init), 0.95), 95)
    }
}
