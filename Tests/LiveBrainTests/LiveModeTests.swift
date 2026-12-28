import XCTest
import Providers
import SkySteerCore
@testable import LiveBrain

@MainActor final class LiveModeTests: XCTestCase {
    private let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector()
    private let calls = Counter(), metrics = LivePerformance()
    private let calm = Array(repeating: UInt8(100), count: Signature.columns * Signature.rows)
    private let point = CGPoint(x: 85, y: 55)

    private func start(_ replies: [[String]], live: Bool = true, adaptive: Bool = false) -> LiveBrain {
        var config = LiveOptions()
        config.adaptiveReasoning = adaptive
        config.liveMode = live
        config.maxTurns = 6
        let calls = calls
        let brain = LiveBrain(options: config, key: "offline", frames: FakeFrames(makeFrame(id: 1, signature: calm)),
                              desktop: desktop, sink: sink, log: nil, onEvent: events.add, reader: { _, _, first, line in
            let n = calls.next()
            first()
            for item in n <= replies.count ? replies[n - 1] : ["done"] { line(item) }
        }, performance: metrics)
        brain.start()
        brain.submit("Use the specified controls")
        return brain
    }

    private func finish(_ brain: LiveBrain, line: UInt = #line) async {
        let ended = await waitUntil(4) { !brain.isTaskOpen }
        XCTAssertTrue(ended, line: line)
        brain.shutdown()
    }

    func testPromptAndParser() {
        XCTAssertFalse(LivePrompt.instructions.contains("click_label"))
        XCTAssertTrue(LivePrompt.liveInstructions.contains("click_label"))
        XCTAssertFalse(LivePrompt.liveInstructions.contains("Stop before using a control"))
        XCTAssertEqual(LiveCondition("click_label Show More"), .click("Show More"))
        XCTAssertEqual(LiveCondition("await_text All done"), .text("All done"))
        XCTAssertEqual(LiveCondition("await_field extra"), .invalid)
        XCTAssertEqual(LiveCondition("click_label"), .invalid)
        XCTAssertEqual(LiveCondition("await_script hello"), .invalid)
        XCTAssertNil(LiveCondition("type click_label Label"))
    }

    func testLiveRequestGroupsBrowserAndFieldChecksWithInput() async throws {
        var options = LiveOptions()
        options.liveMode = true
        let request = LiveRequest(options: options, history: [], frame: makeFrame(id: 1), chain: nil)
        let data = try request.message(chain: nil, lane: nil)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prompt = try XCTUnwrap(body["instructions"] as? String)
        XCTAssertTrue(prompt.contains("open_app Safari, await_browser, key cmd+l, await_field"))
        XCTAssertTrue(prompt.contains("await_text LABEL"))
        XCTAssertTrue(prompt.contains("click_label Details"))

        desktop.front = (42, "com.apple.Safari")
        let field = try XCTUnwrap(desktop.focused.element)
        desktop.texts[field] = ""
        desktop.onFocus = { [weak desktop, sink] in
            if sink.actions.last == .text("test") { desktop?.texts[field] = "test" }
        }
        await finish(start([["open_app Safari", "await_browser", "key cmd+l", "await_field", "type test", "key return"], ["done"]]))
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("test"), .key(KeyChord("return")!)])
        XCTAssertEqual(metrics.localActions, 2)
        XCTAssertEqual(calls.count, 2)
    }

    func testBrowserAddressSubmissionRequiresTheEntireBoundValue() async throws {
        desktop.front = (42, "com.apple.Safari")
        let field = try XCTUnwrap(desktop.focused.element)
        desktop.texts[field] = "test.example/other"
        await finish(start([["key cmd+l", "await_field", "type test", "key return", "key down"], ["done"]]))
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("test")])
        XCTAssertTrue(events.events.contains { $0.reason == .staleTarget })
    }

    func testUnreadableAddressDoesNotSubmitInTheSameReply() async {
        desktop.front = (42, "com.apple.Safari")
        await finish(start([["key cmd+l", "await_field", "type test", "key return"], ["done"]]))
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("test")])
    }

    func testBrowserSuggestionChangeRequiresAnotherLookEvenWithExactValue() async throws {
        desktop.front = (42, "com.apple.Safari")
        desktop.texts[try XCTUnwrap(desktop.focused.element)] = "test"
        await finish(start([["key cmd+l", "await_field", "type test", "key down", "key return"], ["done"]]))
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("test"), .key(KeyChord("down")!)])
    }

    func testFieldAfterInputRequiresAnotherCaptureCheck() async {
        final class Frozen: LiveFrameSource {
            let latest: LiveFrame? = makeFrame(id: 1)
            let checkedAt = nowMs()
        }
        let frames = Frozen()
        let match = await LiveBrain.resolve(.field, frames: frames, desktop: desktop, expectedPID: 42,
                                            geometry: frames.latest!.geometry, earliest: frames.checkedAt,
                                            valid: { true }, timeout: 100)
        guard case .unavailable = match else { return XCTFail("A single capture must not authorize typing") }
    }

    func testStableScreenBeforeInputDoesNotShortenPostInputQuietTime() async {
        let frame = makeFrame(id: 1, signature: calm)
        desktop.matches = [point]
        let input = nowMs()
        desktop.onRecognition = { XCTAssertGreaterThanOrEqual(nowMs() - input, 35) }
        let match = await LiveBrain.resolve(.text("Open"), frames: FakeFrames(frame), desktop: desktop, expectedPID: 42,
                                            geometry: frame.geometry, earliest: input, valid: { true })
        guard case .ready = match else { return XCTFail("The confirmed label should be observed") }
    }

    func testOnlyWholeWordsOfTheUserNameALabel() {
        for (label, words) in [("Details", "Click Next and then details."), ("Save As", "choose “Save as” now"), ("設定", "設定を開いて"), ("Select All…", "select all")] {
            XCTAssertTrue(LiveCondition.isNamed(label, in: ["First", words]), label)
        }
        for (label, words) in [("OK", "Open the book"), ("Rowan", "Press what each screen names"), ("Save As", "save it as is"), ("…", "go on…"), ("Next", "")] {
            XCTAssertFalse(LiveCondition.isNamed(label, in: [words]), label)
        }
    }

    /// The button is on the next screen, so only the user's words can tell a guess from a request.
    func testClaudeCannotQueueAButtonTheUserDidNotName() async {
        func sent(_ provider: ModelProvider, _ words: String, _ reply: [String]) async -> Int {
            let sink = RecordingSink(), replies = Replies([reply, ["done"]])
            var options = LiveOptions(config: ProviderConfig(provider: provider, model: "m", thinking: "low"))
            options.liveMode = true
            desktop.matches = [point]
            let brain = LiveBrain(options: options, key: "test-key", frames: FakeFrames(makeFrame(id: 1, signature: calm)), desktop: desktop,
                                  sink: sink, log: nil, onEvent: { _ in }, reader: { _, _, _, line in replies.next().forEach(line) })
            brain.start()
            brain.submit(words)
            _ = await waitUntil { brain.isTaskOpen }
            await finish(brain)
            return sink.actions.count
        }
        let queued = ["click 100 60", "click_label Open"]
        let guessed = await sent(.claudeAPI, "Go on until it is finished", queued), plan = await sent(.claude, "Go on until it is finished", queued)
        XCTAssertEqual([guessed, plan], [1, 1])
        let named = await sent(.claudeAPI, "Click Next and then Open", queued)
        XCTAssertEqual(named, 2)
        let visible = await sent(.claudeAPI, "Go on until it is finished", ["click_label Open"])
        XCTAssertEqual(visible, 1, "it was chosen from the screen, not guessed")
        let others = await sent(.openAI, "Go on until it is finished", queued)
        XCTAssertEqual(others, 2, "ChatGPT keeps its behavior")
    }

    private final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var left: [[String]]
        init(_ replies: [[String]]) { left = replies }
        func next() -> [String] { lock.withLock { left.isEmpty ? ["done"] : left.removeFirst() } }
    }

    /// A guessed label costs a moment, not the whole check. A screen that has not answered the input yet gets all of it.
    func testAMissingLabelIsGivenUpOnlyOnceTheNewScreenHasSettled() async {
        func time(_ capturedAt: Double, patience: Double?) async -> Double {
            let made = makeFrame(id: 2, signature: calm), began = nowMs()
            let frame = LiveFrame(id: 2, jpeg: made.jpeg, geometry: made.geometry, capturedAt: capturedAt, signature: made.signature,
                                  pixels: made.pixels, width: made.width, height: made.height)
            let match = await LiveBrain.resolve(.click("Open"), frames: FakeFrames(frame), desktop: desktop, expectedPID: 42, geometry: frame.geometry,
                                                earliest: began, patience: patience, valid: { true }, timeout: 700)
            if case .unavailable = match {} else { XCTFail("nothing may be clicked") }
            return nowMs() - began
        }
        let settled = await time(nowMs() + 5, patience: 150)
        XCTAssertGreaterThanOrEqual(settled, 150)
        XCTAssertLessThan(settled, 500)
        let unanswered = await time(nowMs() - 50, patience: 150), patient = await time(nowMs() + 5, patience: nil)
        XCTAssertGreaterThanOrEqual(min(unanswered, patient), 690)
        XCTAssertNil(LiveOptions().labelPatience, "ChatGPT keeps its timing")
        XCTAssertNil(LiveOptions(config: ProviderConfig(provider: .antigravity, model: "gemini")).labelPatience)
    }

    func testOnlyConfirmedTimeOnANewCaptureCountsAsAlreadySettled() {
        let frame = makeFrame(id: 100, signature: calm)
        XCTAssertFalse(frame.held(for: 35, checkedAt: 100, after: nil), "A stalled capture has no later check")
        XCTAssertFalse(frame.held(for: 35, checkedAt: 134, after: 99))
        XCTAssertTrue(frame.held(for: 35, checkedAt: 135, after: 99))
        XCTAssertFalse(frame.held(for: 35, checkedAt: 200, after: 100), "The capture must postdate input")
        XCTAssertFalse(frame.held(for: 35, checkedAt: 200, after: 120))
    }

    func testAnAlreadySettledChangeStillDropsTheOldPlan() async throws {
        let frames = FakeFrames(makeFrame(id: 1, signature: calm))
        let changed = makeFrame(id: 2, signature: Array(repeating: 200, count: calm.count))
        let server = FakeServer()
        server.reply = { request, _ in
            if request.number == 1 {
                frames.latest = changed
                request.answer(["wait 1500", "click 100 60"])
            } else { request.answer(["done"]) }
        }
        var options = LiveOptions()
        options.liveMode = true
        let brain = LiveBrain(options: options, key: PlanAccess.reference, frames: frames, desktop: desktop,
                              sink: sink, log: nil, onEvent: events.add, reader: { _, _, _, _ in throw Rejection.invalid },
                              connect: { try server.connect() })
        brain.start()
        brain.submit("Wait for the change")
        await finish(brain)
        XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2])
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertTrue(try XCTUnwrap(server.requests.last).text.contains("lines after it did not run"))
    }

    func testCorrectionDuringRecognitionDropsMatch() async {
        let gate = LiveGate(), ticket = gate.ticket
        desktop.onRecognition = { gate.advance() }
        desktop.matches = [point]
        let frame = makeFrame(id: 1, signature: calm)
        let match = await LiveBrain.resolve(.click("Open"), frames: FakeFrames(frame), desktop: desktop, expectedPID: 42,
                                            geometry: frame.geometry, earliest: nil, valid: { gate.isCurrent(ticket) })
        guard case .unavailable = match else { return XCTFail("Stale match survived correction") }
        XCTAssertFalse(gate.isCurrent(ticket))
    }

    func testLocalClickRequiresOneVisibleAndAccessibleTarget() async {
        desktop.matches = [point]
        await finish(start([["click_label Open"]]))
        XCTAssertEqual(sink.actions, [.click(point, count: 1)])
        XCTAssertEqual(metrics.localActions, 1)
        XCTAssertEqual(metrics.requests, 2)
        XCTAssertNotNil(metrics.duration)
    }

    func testFirstActionStartsAtSubmissionAndSkipsWaits() async throws {
        await finish(start([["wait 45", "click 100 60"], ["done"]]))
        let first = try XCTUnwrap(metrics.firstAction)
        XCTAssertGreaterThanOrEqual(first, 45)
        XCTAssertLessThanOrEqual(first, try XCTUnwrap(metrics.duration))
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testAdaptiveMetricsAndReadOnlyConditions() async {
        desktop.matches = [point]
        await finish(start([["plan_task"], ["task_brief Check the value"], ["review_task"],
                            ["click_label Open", "key return"], ["answer Checked"]], adaptive: true))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(metrics.planningTurns, 1)
        XCTAssertEqual(metrics.reviewTurns, 2)
        XCTAssertEqual(metrics.requestedEffort, "high")
    }

    func testDisabledModeDoesNotRunConditionOrItsDependents() async {
        desktop.matches = [point]
        await finish(start([["click_label Open", "key return"]], live: false))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(metrics.requests, 0)
    }

    func testAmbiguousLabelDropsTrailingInput() async {
        desktop.matches = [point, CGPoint(x: 20, y: 20)]
        await finish(start([["click_label Open", "key return"]]))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertNil(metrics.firstAction)
        XCTAssertFalse(events.saidDone())
    }

    func testReplacedElementWithIdenticalTitleIsRefused() async {
        desktop.matches = [point]
        desktop.targets = [known("Open"), known("Open")]
        await finish(start([["click_label Open", "key return"]]))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testReplacementWindowWhileRecognizingCannotReceiveInput() async {
        desktop.matches = [point]
        desktop.onRecognition = { [desktop] in
            desktop.windowList = [WindowStamp(id: 99, pid: 42, bounds: desktop.display(), isOwn: false)]
        }
        await finish(start([["click_label Open", "key return"]]))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testUnseenResultRequiresNewReadOnlyTurnBeforeAnswer() async {
        desktop.matches = [point]
        await finish(start([["click_label Open", "answer Predicted"], ["answer Verified"]]))
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(events.events.filter { $0.kind == .answered }.compactMap { $0.note }, ["Verified"])
    }

    func testPartialConditionsCannotMaskRepeatedFailures() async {
        desktop.matches = [point, CGPoint(x: 15, y: 35)]
        await finish(start(Array(repeating: ["await_field", "click_label Open", "key return"], count: 5)))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testFieldConditionCannotAuthorizeCoordinateInput() async {
        await finish(start([["await_field", "click 70 60", "type hello"]]))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testPasswordFieldNeverSatisfiesCondition() async {
        desktop.focused = known("Secret", role: "AXTextField", isPassword: true)
        await finish(start([["await_field", "type hello"]]))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testReadyTextField() async {
        await finish(start([["await_field", "type hello"]]))
        XCTAssertEqual(sink.actions, [.text("hello")])
        XCTAssertEqual(metrics.localActions, 1)
    }

    func testBrowserConditionRejectsEditor() async {
        let frame = makeFrame(id: 1, signature: calm)
        let result = await LiveBrain.resolve(.browser, frames: FakeFrames(frame), desktop: desktop, expectedPID: 42,
                                              geometry: frame.geometry, earliest: nil, valid: { true }, timeout: 35)
        guard case .unavailable = result else { return XCTFail("Editor is not a browser") }
        desktop.front = (42, "com.apple.Safari")
        let ready = await LiveBrain.resolve(.browser, frames: FakeFrames(frame), desktop: desktop, expectedPID: 42,
                                             geometry: frame.geometry, earliest: nil, valid: { true })
        guard case .ready = ready else { return XCTFail("Browser in front") }
    }

    func testStopWhileWaitingForTextInvalidatesInput() async {
        let scanned = Counter()
        desktop.onRecognition = { _ = scanned.next() }
        let brain = start([["click_label Open", "key return"]])
        let observed = await waitUntil { scanned.count > 0 }
        XCTAssertTrue(observed)
        brain.stopTask()
        desktop.matches = [point]
        try? await Task.sleep(for: .milliseconds(100))
        await finish(brain)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(calls.count, 1)
    }

    func testConditionalObservationEndsTheTurnBeforeInput() async {
        desktop.matches = [point]
        await finish(start([["await_text Open", "key return"]]))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(calls.count, 2)
    }

    func testRepeatsReplanOnceThenPause() async {
        await finish(start(Array(repeating: ["key down"], count: 5)))
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(metrics.repeats, 2)
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testSceneClockAndNavigationCycles() {
        let first = makeFrame(id: 1, signature: calm)
        let second = makeFrame(id: 2, signature: calm.map { $0 + 60 })
        let clock = SceneClock()
        clock.see(first)
        clock.see(second)
        clock.see(first)
        clock.see(makeFrame(id: 3, signature: second.signature))
        XCTAssertEqual(clock.current.changed, second.capturedAt)
        XCTAssertEqual(clock.current.samples, 2)
        func entry(_ frame: LiveFrame) -> ProgressWatch.Entry {
            .init(action: .click(x: 80, y: 50, .left), pid: 42, window: 1, focus: nil,
                  image: frame.signature, geometry: frame.geometry)
        }
        var watch = ProgressWatch()
        for item in [first, second, first, second] {
            XCTAssertFalse(watch.repeats(entry(item)))
            watch.sent(entry(item))
        }
        XCTAssertTrue(watch.repeats(entry(first)))
        XCTAssertFalse(watch.repeats(entry(second)))
    }

    func testSyntheticTwoButtonTaskWithLocalVision() async {
        // Hold model time fixed. Only the in-memory screen can receive these clicks.
        for live in [false, true] {
            let screen = BenchmarkScreen(), desktop = BenchmarkDesktop(screen)
            var config = LiveOptions()
            config.liveMode = live
            config.maxTurns = 4
            let calls = Counter(), events = Collector(), metrics = LivePerformance()
            let replies = live ? [["click 280 300", "click_label Finish"], ["done"]]
                               : [["click 280 300"], ["click 680 300"], ["done"]]
            let brain = LiveBrain(options: config, key: "offline", frames: screen, desktop: desktop,
                                  sink: screen, log: nil, onEvent: events.add, reader: { _, _, first, line in
                let n = calls.next()
                try await Task.sleep(for: .milliseconds(150))
                first()
                for item in n <= replies.count ? replies[n - 1] : ["done"] { line(item) }
            }, performance: metrics)
            brain.start()
            let start = nowMs()
            brain.submit("Use the specified controls")
            await finish(brain)
            print("Two buttons live=\(live) elapsed_ms=\(Int(nowMs() - start)) requests=\(calls.count)")
            XCTAssertEqual(screen.result.step, 2)
            XCTAssertEqual(screen.result.errors, 0)
            XCTAssertEqual(calls.count, live ? 2 : 3)
            XCTAssertEqual(metrics.localActions, live ? 1 : 0)
            XCTAssertTrue(events.saidDone())
        }
    }
}
