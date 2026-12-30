import Foundation
import Providers
import XCTest
@testable import LiveBrain

@MainActor final class AdaptiveWorkTests: XCTestCase {
    private let sink = RecordingSink(), events = Collector(), requests = Requests()
    private let frames = FakeFrames(makeFrame(id: 1))

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var background: [[String: Any]] = []
        var adviceCount: Int { lock.withLock { background.count } }
        var adviceEffort: String? { lock.withLock { (background.first?["reasoning"] as? [String: String])?["effort"] } }
        private var bodies: [[String: Any]] = []
        func add(_ request: URLRequest) throws -> Int {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            return lock.withLock {
                if (body["instructions"] as? String)?.hasPrefix("Advise a colleague") == true {
                    background.append(body)
                    return -1
                }
                bodies.append(body)
                return bodies.count - 1
            }
        }
        var count: Int { lock.withLock { bodies.count } }
        var efforts: [String] {
            lock.withLock { bodies.compactMap { ($0["reasoning"] as? [String: String])?["effort"] } }
        }
        func screen(_ index: Int) -> String {
            lock.withLock {
                guard bodies.indices.contains(index), let input = bodies[index]["input"] as? [[String: Any]],
                      let parts = input.last?["content"] as? [[String: Any]] else { return "" }
                return parts.first?["text"] as? String ?? ""
            }
        }
    }

    private func start(_ replies: [[String]], delay: Int? = nil, slowAdvice: Bool = false,
                       before: @escaping @Sendable (Int) -> Void = { _ in }) -> LiveBrain {
        var options = LiveOptions()
        options.effort = "none"
        options.adaptiveReasoning = true
        options.settle = 10
        let (requests, events) = (requests, events)
        let brain = LiveBrain(options: options, key: "k", frames: frames, desktop: FakeDesktop(),
                              sink: sink, log: nil, onEvent: { events.add($0) }, reader: { request, _, first, line in
            let index = try requests.add(request)
            first()
            if index == -1 {
                if slowAdvice { try? await Task.sleep(for: .seconds(8)) }
                line("goal_check Compare subtotals")
                return
            }
            before(index)
            if index == delay { try? await Task.sleep(for: .milliseconds(300)) }
            for text in replies.indices.contains(index) ? replies[index] : ["finish unverified"] { line(text) }
        })
        brain.start()
        brain.submit("Prepare a summary")
        return brain
    }

    private func finish(_ brain: LiveBrain, line: UInt = #line) async {
        let ended = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(ended, line: line)
        brain.shutdown()
    }

    func testPlanningAndReviewCannotExecuteTrailingCommands() async {
        let brain = start([["plan_task", "click 10 20"], ["task_brief Compare totals", "key return"],
                           ["click 100 60", "review_task"], ["refine_task Missing label", "click 30 20"],
                           ["type Total"], ["review_task"], ["done"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "high", "medium", "high", "medium", "none", "high"])
        XCTAssertTrue(requests.screen(4).contains("Missing label"))
        XCTAssertTrue(requests.screen(6).contains("Compare totals"))
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertTrue(events.kinds().contains(.finished))
    }

    func testDirectInputInsteadOfCritiqueFailsClosed() async {
        let brain = start([["plan_task"], ["task_brief Check result"], ["click 100 60", "review_task"],
                           ["key return", "done"]])
        await finish(brain)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(events.kinds().contains(.finishedUnverified))
    }

    func testEarlyDoneCannotReopenExecution() async {
        let brain = start([["plan_task"], ["task_brief Check result"], ["click 100 60", "done"],
                           ["refine_task Retry", "key return"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "high", "medium", "high"])
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(events.kinds().contains(.finishedUnverified))
    }

    func testCorrectionDropsDelayedCritiqueAndOldBrief() async {
        let brain = start([["plan_task"], ["task_brief Old goal"], ["review_task"],
                           ["refine_task Obsolete", "click 10 20"], ["done"]], delay: 3)
        let reached = await waitUntil { self.requests.count == 4 }
        XCTAssertTrue(reached)
        brain.submit("Use the other field")
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "high", "medium", "high", "none"])
        XCTAssertFalse(requests.screen(4).contains("Old goal"))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testBriefSurvivesCompactionAndContinueWithoutReplaying() async {
        var replies = [["plan_task"], ["task_brief Preserve totals"], ["click 100 60"]]
        replies += Array(repeating: ["note Checked"], count: 42)
        replies += [["review_task"], ["refine_task Late"], ["review_task"], ["done"]]
        let brain = start(replies, delay: 46)
        let reached = await waitUntil { self.requests.count == 47 }
        XCTAssertTrue(reached)
        XCTAssertTrue(requests.screen(46).contains("Preserve totals"))
        brain.stopTask(.takeoverEscape)
        _ = await waitUntil { !brain.isTaskOpen }
        brain.continueTask()
        await finish(brain)
        XCTAssertTrue(requests.screen(47).contains("Preserve totals"))
        XCTAssertTrue(events.kinds().contains(.finished))
        XCTAssertEqual(requests.efforts.last, "high")
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testRecoveryBoostIsTemporary() async {
        let brain = start([["finish stuck"], ["click 100 60"], ["done"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "high", "none"])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testNewEvidenceAllowsOneReplanThenReturnsToBaseline() async {
        let brain = start([["plan_task"], ["task_brief Original"], ["plan_task"], ["task_brief Revised"],
                           ["review_task"], ["answer Final result"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "high", "medium", "high", "medium", "high"])
        XCTAssertTrue(requests.screen(3).contains("Original"))
        XCTAssertTrue(requests.screen(5).contains("Revised"))
        XCTAssertFalse(requests.screen(5).contains("Original"))
        XCTAssertTrue(events.kinds().contains(.answered))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testSimpleVerificationDoesNotBoostEffort() async {
        let brain = start([["click 100 60", "done"], ["done"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "none"])
        XCTAssertEqual(requests.adviceCount, 0)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testRefusedActionRaisesEffortForOneDecision() async {
        let brain = start([["click 900 900"], ["click 100 60"], ["done"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "medium", "none"])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testLongDirectRunNeverWaitsForBackgroundStrategy() async {
        let batch = [["click 20 20"], ["click 30 30"], ["click 40 40"], ["click 50 50"]]
        let brain = start(batch + batch + batch + [["done"]], slowAdvice: true)
        await finish(brain)
        XCTAssertEqual(requests.efforts, Array(repeating: "none", count: 13))
        XCTAssertEqual(requests.adviceCount, 1)
        XCTAssertEqual(requests.adviceEffort, "high")
        XCTAssertEqual(sink.actions.count, 12)
        XCTAssertTrue(events.kinds().contains(.finished))
    }

    func testAdviceIsOptionalContextAndNeverRunsAsInput() async {
        let brain = start([["plan_task"], ["task_brief Check totals"], ["click 20 20"], ["click 30 30"],
                           ["click 40 40"], ["review_task"], ["done"]], delay: 4)
        await finish(brain)
        XCTAssertTrue((4...5).contains { requests.screen($0).contains("Compare subtotals") })
        XCTAssertEqual(requests.adviceCount, 1)
        XCTAssertEqual(sink.actions.count, 3)
    }

    func testUncertaintyCanRecoverDistinctMissingWorkBeforeCompletion() async {
        let brain = start([["click 30 30"], ["finish unverified Missing title"],
                           ["refine_task Add missing title", "key return"], ["type Title", "review_task"], ["done"]])
        await finish(brain)
        XCTAssertEqual(requests.efforts, ["none", "none", "high", "medium", "high"])
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertTrue(events.kinds().contains(.finished))
    }

    func testAReviewThatIsBeingVerifiedStillWaitsForALateConfirmation() async {
        let frames = frames
        let cells = Signature.columns * Signature.rows
        frames.latest = makeFrame(id: 1, signature: [UInt8](repeating: 100, count: cells))
        // Done while the whole screen changes leaves the review and checks. The confirmation comes during that check.
        let brain = start([["click 30 30"], ["finish unverified"], ["done"], ["inspect"], ["done"]]) { index in
            if index == 2 { frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 160, count: cells)) }
            if index == 3 { frames.latest = makeFrame(id: 3, signature: [UInt8](repeating: 220, count: 40) + [UInt8](repeating: 160, count: cells - 40)) }
        }
        await finish(brain)
        XCTAssertEqual(requests.count, 5)
        XCTAssertTrue(events.kinds().contains(.finished))
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testPersistentUncertaintyExplainsPauseAndContinueLeavesReview() async {
        let brain = start([["click 30 30"], ["finish unverified Pending"], ["finish unverified Waiting for results"],
                           ["click 80 80"], ["done"]])
        _ = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(brain.canContinue)
        XCTAssertEqual(events.events.last?.note, "Waiting for results")
        XCTAssertEqual(sink.actions.count, 1)
        brain.continueTask()
        await finish(brain)
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertTrue(events.kinds().contains(.finished))
    }

    func testUncertainEffectCannotBeDispatchedAgainByRecovery() async {
        let brain = start([["type Total", "finish unverified No receipt"], ["refine_task Retry"], ["type Total", "key return"]])
        await finish(brain)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(events.events.last?.note?.contains("repeat") == true)
        XCTAssertTrue(events.kinds().contains(.finishedUnverified))
    }

    func testNewWordsInvalidateBackgroundAdvice() async {
        let brain = start([["click 30 30"], ["click 40 40"], ["click 50 50"], ["click 60 60"],
                           ["key return"], ["done"]], delay: 4, slowAdvice: true)
        let pending = await waitUntil { self.requests.adviceCount == 1 && self.requests.count == 5 }
        XCTAssertTrue(pending)
        brain.submit("Use the other field")
        await finish(brain)
        XCTAssertFalse(requests.screen(5).contains("Compare subtotals"))
        XCTAssertEqual(sink.actions.count, 4)
    }

    func testUncertainBeforeAnyInputStillPausesWithReason() async {
        let brain = start([["finish unverified"], ["finish unverified"]])
        _ = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(brain.canContinue)
        XCTAssertTrue(events.kinds().contains(.finishedUnverified))
        XCTAssertFalse(events.events.last?.note?.isEmpty ?? true)
        XCTAssertTrue(sink.actions.isEmpty)
        brain.shutdown()
    }

    func testReviewBudgetAndEffortBounds() {
        var work = AdaptiveWork()
        XCTAssertTrue(work.accept(.plan))
        XCTAssertFalse(work.accept(.plan))
        var options = LiveOptions()
        options.effort = "xhigh"
        XCTAssertEqual(work.effort(for: options), "xhigh")
        XCTAssertTrue(work.accept(.brief("Goal")))
        for _ in 0..<2 {
            XCTAssertTrue(work.accept(.review))
            XCTAssertTrue(work.accept(.refine("Gap")))
        }
        XCTAssertTrue(work.accept(.review))
        XCTAssertFalse(work.accept(.refine("Again")))
        options.model = "custom"
        options.effort = "none"
        XCTAssertEqual(work.effort(for: options), "low")
    }
}
