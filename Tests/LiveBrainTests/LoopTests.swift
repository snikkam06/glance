import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The live pacing: lines run as they arrive, at most six per turn, a refusal drops the rest and looks again.
@MainActor final class LoopTests: XCTestCase {
    private func brain(lines: [[String]], frames: FakeFrames, sink: any InputSink, events: Collector,
                       log: LiveRunLog? = nil, desktop: FakeDesktop? = nil, beforeLines: (@Sendable (Int) -> Void)? = nil) -> (LiveBrain, Counter) {
        let calls = Counter()
        let reader: LiveReader = { _, log, first, onLine in
            let call = calls.next()
            log?.write("request_sent")
            beforeLines?(call)
            first()
            for line in call <= lines.count ? lines[call - 1] : ["done"] { onLine(line) }
        }
        let brain = LiveBrain(options: LiveOptions(), key: "sk-test-secret", frames: frames, desktop: desktop ?? FakeDesktop(), sink: sink,
                              log: log, onEvent: { events.add($0) }, reader: reader)
        brain.start()
        return (brain, calls)
    }

    func testRunsLinesAndFinishes() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [["click 100 60", "click 20 20", "done"], ["done Opened"]], frames: FakeFrames(makeFrame(id: 1)),
                                        sink: sink, events: events)
        brain.submit("Open the File menu")
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 2, "Commands run from one response; only the end is checked on another picture")
        XCTAssertEqual(sink.actions.count, 2)
        let kinds = events.kinds()
        XCTAssertEqual(kinds.first, .instruction)
        XCTAssertTrue(kinds.contains(.request))
        XCTAssertTrue(kinds.contains(.firstDelta))
        XCTAssertEqual(kinds.filter { $0 == .posted }.count, 2)
        XCTAssertEqual(events.events.last?.note, "Opened")
        XCTAssertEqual(Set(events.events.map(\.run)).count, 1)
    }

    func testAtMostSixCommandsPerTurn() async {
        let sink = RecordingSink(), events = Collector()
        let eight = (0..<8).map { "click \(10 + $0 * 10) 20" }
        let (brain, calls) = self.brain(lines: [eight, ["done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Click everything")
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions.count, 6)
        XCTAssertEqual(calls.count, 2)
    }

    func testStaleRefusalDropsRestOfTurnAndLooksAgain() async {
        let sink = RecordingSink(), events = Collector()
        let frames = FakeFrames(makeFrame(id: 1))
        let (brain, calls) = self.brain(lines: [["click 100 60", "click 20 20"], ["click 20 20"]], frames: frames,
                                        sink: sink, events: events, beforeLines: { call in
            // A popup lands on the target while the first response streams in.
            if call == 1 { frames.latest = makeFrame(id: 2, mark: CGRect(x: 80, y: 50, width: 40, height: 20)) }
        })
        brain.submit("Export the PDF")
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "Only the replanned click ran")
        let rejected = events.events.filter { $0.kind == .rejected }
        XCTAssertEqual(rejected.map(\.reason), [.staleTarget])
        XCTAssertGreaterThan(rejected.first?.changed ?? 0, 0.08)
    }

    func testStopEndsTaskOnceAndVoidsPosts() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 2000", "click 100 60"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: sink, events: events)
        brain.submit("Wait then click")
        _ = await waitUntil { events.kinds().contains(.command) }
        brain.stopTask(.takeoverClick)
        brain.stopTask(.cancelled)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        let terminal = events.events.filter { [.stopped, .finished, .failed].contains($0.kind) }
        XCTAssertEqual(terminal.count, 1)
        XCTAssertEqual(terminal.first?.reason, .takeoverClick)
    }

    func testNewWordsReplanAndAdvanceTheRun() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 1500"], ["done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Zoom in")
        _ = await waitUntil { events.kinds().contains(.command) }
        let first = brain.run
        brain.submit("No, export the report instead")
        XCTAssertGreaterThan(brain.run, first)
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(events.events.last?.run, brain.run)
    }

    func testRepliesWithoutACommandNeverCountAsDone() async {
        for reply in [[], ["I would click the File menu."], ["I cannot do that.", "done"], ["click here now please"]] as [[String]] {
            let sink = RecordingSink(), events = Collector()
            let (brain, calls) = self.brain(lines: Array(repeating: reply, count: 10), frames: FakeFrames(makeFrame(id: 1)),
                                            sink: sink, events: events)
            brain.submit("Open the File menu")
            let failed = await waitUntil { events.kinds().contains(.failed) }
            XCTAssertTrue(failed)
            XCTAssertFalse(events.saidDone(), "\(reply)")
            XCTAssertEqual(events.events.last?.reason, .invalid)
            XCTAssertEqual(calls.count, LiveBrain.maxEmptyReplies)
            XCTAssertTrue(sink.actions.isEmpty)
        }
    }

    func testDoneAfterOnlyRefusalsFailsWithTheReason() async {
        let sink = RecordingSink(), events = Collector(), desktop = FakeDesktop()
        desktop.windowList.insert(WindowStamp(id: 8, pid: getpid(), bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: true), at: 0)
        let (brain, _) = self.brain(lines: [["click 100 60"], ["wait 1", "click 20 20"], ["done"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: sink, events: events, desktop: desktop)
        brain.submit("Click the blue target")
        let failed = await waitUntil { events.kinds().contains(.failed) }
        XCTAssertTrue(failed)
        XCTAssertFalse(events.saidDone())
        XCTAssertEqual(events.events.last?.reason, .ownWindow)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testDoneStillCountsWhenNothingWasNeededOrSomethingRan() async {
        for lines in [[["done Already open"]], [["click 500 60"], ["click 20 20", "done"]]] as [[[String]]] {
            let events = Collector()
            let (brain, _) = self.brain(lines: lines, frames: FakeFrames(makeFrame(id: 1)), sink: RecordingSink(), events: events)
            brain.submit("Open the File menu")
            let finished = await waitUntil { events.saidDone() }
            XCTAssertTrue(finished)
        }
    }

    func testUnusableReplyIsLoggedByReasonOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-log-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder), events = Collector()
        let (brain, _) = self.brain(lines: [["The secret plan"], ["click one two"], ["click 20 20", "done"]], frames: FakeFrames(makeFrame(id: 1)),
                                    sink: RecordingSink(), events: events, log: log)
        brain.submit("Open the File menu")
        _ = await waitUntil { events.saidDone() }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        for reason in ["not_a_command", "text_only", "bad_number", #""name":"click""#] { XCTAssertTrue(text.contains(reason), reason) }
        XCTAssertFalse(text.contains("secret plan"))
        XCTAssertFalse(text.contains("one two"))
    }

    func testSidewaysScrollIsRefusedNotTurnedIntoAnUpwardOne() async {
        for direction in ["left", "right"] {
            XCTAssertThrowsError(try Step(line: "scroll 100 60 \(direction) 5")) {
                XCTAssertEqual($0 as? CommandError, CommandError(message: "scroll: direction must be up or down", code: "unsupported_value"))
            }
        }
        let sink = RecordingSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [["scroll 100 60 left", "click 20 20"], ["scroll 100 60 down 3"]],
                                        frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Scroll the table")
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(sink.actions, [.scroll(CGPoint(x: 100, y: 60), lines: 3)])
    }

    func testRejectedLinesHaveFixedCodes() {
        let cases = ["click 10": "missing_value", "click a b": "bad_number", "click 1 2 left 4": "too_many_values",
                     "key hyperspace": "unsupported_key", "click 1 2 triple": "unsupported_value", "type": "missing_value",
                     "Sure, I will": "not_a_command"]
        for (line, code) in cases {
            XCTAssertThrowsError(try Step(line: line), line) { XCTAssertEqual(($0 as? CommandError)?.code, code, line) }
        }
        XCTAssertEqual(Step.knownName(in: "- click a b"), "click")
        XCTAssertNil(Step.knownName(in: "Sure, I will"))
    }

    // MARK: Takeover monitor

    func testExecuteAsksTheModelNothingUntilTheMonitorIsReady() async {
        for spoken in [false, true] {
            let sink = MonitoredSink(), events = Collector()
            sink.listening = false
            let (brain, calls) = self.brain(lines: [["click 20 20", "done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
            if spoken { brain.hear(text: "Open the File menu", ticket: brain.gate.advance()) } else { brain.submit("Open the File menu") }
            let stopped = await waitUntil { events.kinds().contains(.stopped) && !brain.isTaskOpen }
            XCTAssertTrue(stopped)
            XCTAssertEqual(events.events.last?.reason, .listeningLost)

            sink.listening = true
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(calls.count, 0, "no request, and nothing is sent again by itself")
            brain.submit("Open the File menu")
            let finished = await waitUntil { events.saidDone() }
            XCTAssertTrue(finished)
            XCTAssertEqual(calls.count, 2)
        }
    }

    func testMonitorLostDuringATaskStopsBeforeTheNextRequest() async {
        let sink = MonitoredSink(), events = Collector()
        let (brain, calls) = self.brain(lines: [["wait 1"], ["done"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events,
                                        beforeLines: { _ in sink.listening = false })
        brain.submit("Open the File menu")
        let stopped = await waitUntil { events.kinds().contains(.stopped) }
        XCTAssertTrue(stopped)
        XCTAssertEqual(calls.count, 1)
    }

    // MARK: Waiting for the screen

    private static let calm = [UInt8](repeating: 100, count: 2560)
    private static func signature(changedCells: Int) -> [UInt8] { [UInt8](repeating: 200, count: changedCells) + calm.dropFirst(changedCells) }

    func testWaitEndsWhenTheScreenChangesAndDropsTheOldPlan() async {
        let sink = RecordingSink(), events = Collector(), frames = FakeFrames(makeFrame(id: 1, signature: Self.calm))
        let (brain, calls) = self.brain(lines: [["wait 5000", "click 100 60", "done"], ["click 20 20"]], frames: frames,
                                        sink: sink, events: events)
        let started = nowMs()
        brain.submit("Close the warning when it shows up")
        _ = await waitUntil { events.kinds().contains(.command) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(calls.count, 1)
        frames.latest = makeFrame(id: 2, signature: Self.signature(changedCells: 40))
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertLessThan(nowMs() - started, 2000)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)], "neither the old click nor the old done counted")
        XCTAssertEqual(calls.count, 3)
    }

    func testNewFramesWithoutARealChangeDoNotEndTheWait() async {
        let sink = RecordingSink(), events = Collector(), frames = FakeFrames(makeFrame(id: 1, signature: Self.calm))
        let (brain, calls) = self.brain(lines: [["wait 300", "click 100 60"]], frames: frames, sink: sink, events: events)
        let started = nowMs()
        brain.submit("Wait a moment, then click")
        // A caret or clock: few cells, in every new frame.
        for id in 2..<12 {
            frames.latest = makeFrame(id: id, signature: Self.signature(changedCells: id % 2 * 3))
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let finished = await waitUntil { events.saidDone() }
        XCTAssertTrue(finished)
        XCTAssertGreaterThanOrEqual(nowMs() - started, 300)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(calls.count, 2)
    }

    func testAScreenThatNeverRestsDoesNotUseUpEveryTurn() async throws {
        let frames = FakeFrames(makeFrame(id: 2, signature: Self.signature(changedCells: 40))), gate = LiveGate(), desktop = FakeDesktop()
        let executor = Executor(sink: RecordingSink(), gate: gate, desktop: desktop, frames: frames)
        let start = nowMs()
        var early: [Bool] = []
        for _ in 0..<4 {
            let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1, signature: Self.calm), windows: desktop.windowList)
            _ = await executor.perform(try Step(line: "wait 60"), context)
            early.append(executor.wokeEarly)
        }
        XCTAssertEqual(early, [true, true, true, true], "no changed screen may release a preplanned click")
        XCTAssertGreaterThanOrEqual(nowMs() - start, 180, "successive changes are coalesced locally")
    }

    func testIdenticalScreenWaitLoopPausesAndCanContinue() async {
        let sink = RecordingSink(), events = Collector(), frames = FakeFrames(makeFrame(id: 1, signature: Self.calm))
        let (brain, calls) = self.brain(lines: Array(repeating: ["wait 1"], count: 5) + [["done"]],
                                        frames: frames, sink: sink, events: events)
        brain.submit("Wait for this page")
        _ = await waitUntil(6) { !brain.isTaskOpen }
        XCTAssertEqual(calls.count, 5)
        XCTAssertEqual(events.events.last?.reason, .stuck)
        XCTAssertTrue(brain.canContinue)
        brain.continueTask()
        _ = await waitUntil { events.saidDone() }
        XCTAssertEqual(calls.count, 6)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testThirdWaitStillReactsToAReadyScreen() async throws {
        let frames = FakeFrames(makeFrame(id: 2, signature: Self.signature(changedCells: 40)))
        let gate = LiveGate(), desktop = FakeDesktop()
        let executor = Executor(sink: RecordingSink(), gate: gate, desktop: desktop, frames: frames)
        let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1, signature: Self.calm), windows: desktop.windowList)
        for _ in 0..<2 { _ = await executor.perform(try Step(line: "wait 150"), context) }
        let start = nowMs()
        _ = await executor.perform(try Step(line: "wait 1500"), context)
        XCTAssertTrue(executor.wokeEarly)
        XCTAssertLessThan(nowMs() - start, 500)
    }

    func testRepeatedStaleClicksHaveABudgetEvenWithWaitsBetweenThem() async {
        let sink = RecordingSink(), events = Collector(), frames = FakeFrames(makeFrame(id: 1))
        let script = Array(repeating: [["click 100 60", "key return"], ["wait 1"]], count: 6).flatMap { $0 }
        let (brain, calls) = self.brain(lines: script, frames: frames, sink: sink, events: events, beforeLines: { call in
            if call % 2 == 1 { frames.latest = makeFrame(id: call + 1, fill: call % 4 == 1 ? 200 : 100) }
        })
        brain.submit("Press the moving button")
        _ = await waitUntil { !brain.isTaskOpen }
        XCTAssertEqual(calls.count, 5)
        XCTAssertEqual(events.events.last?.reason, .stuck)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertTrue(brain.canContinue)
    }

    func testStaleTargetSettlesBeforeNextRequest() async {
        let sink = RecordingSink(), events = Collector(), frames = FakeFrames(makeFrame(id: 1))
        let (brain, calls) = self.brain(lines: [["click 100 60"], ["click 20 20"]], frames: frames,
                                        sink: sink, events: events, beforeLines: { call in
            if call == 1 { frames.latest = makeFrame(id: 2, fill: 200) }
        })
        brain.submit("Click the button")
        _ = await waitUntil { events.kinds().contains(.rejected) }
        for id in 3...6 {
            try? await Task.sleep(for: .milliseconds(30))
            frames.latest = makeFrame(id: id, fill: id % 2 == 1 ? 100 : 200)
        }
        XCTAssertEqual(calls.count, 1, "do not send the animation to the model again")
        _ = await waitUntil { events.saidDone() }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1)])
        XCTAssertEqual(calls.count, 3)
    }

    func testStopInterruptsAWait() async {
        let events = Collector()
        let (brain, _) = self.brain(lines: [["wait 5000", "click 100 60"]], frames: FakeFrames(makeFrame(id: 1, signature: Self.calm)),
                                    sink: RecordingSink(), events: events)
        brain.submit("Wait")
        _ = await waitUntil { events.kinds().contains(.command) }
        brain.stopTask(.takeoverClick)
        let closed = await waitUntil(1) { !brain.isTaskOpen }
        XCTAssertTrue(closed)
    }

    func testWordsFromBeforeAStopStayDropped() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, _) = self.brain(lines: [["wait 2000", "click 100 60"]], frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Open the report")
        let late = brain.gate.ticket
        _ = await waitUntil { events.kinds().contains(.command) }
        brain.gate.advance(stop: true)
        brain.stopTask(.takeoverClick, advance: false)
        brain.hear(text: "Open the report now", ticket: late)
        brain.hearEarlier(text: "Open the report now", ticket: late)
        let closed = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(closed)
        XCTAssertFalse(brain.isAwaitingSpeech)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.kinds().filter { $0 == .stopped }.count, 1)
    }

    func testModelErrorFailsTheRun() async {
        let events = Collector()
        let reader: LiveReader = { _, _, _, _ in throw CommandError(message: "HTTP 401 invalid key") }
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(),
                              sink: RecordingSink(), log: nil, onEvent: { events.add($0) }, reader: reader)
        brain.start()
        brain.submit("Open the File menu")
        let failed = await waitUntil { events.kinds().contains(.failed) }
        XCTAssertTrue(failed)
        XCTAssertEqual(events.events.last?.reason, .modelFailed)
    }

    func testLogKeepsNoKeyNoTextAndMarksBrain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-log-\(UUID().uuidString)").path
        let log = try LiveRunLog(folder: folder)
        let sink = RecordingSink(), events = Collector()
        let frames = FakeFrames(makeFrame(id: 1))
        let (brain, _) = self.brain(lines: [["type secret words", "click 100 60", "done"]], frames: frames, sink: sink,
                                    events: events, log: log)
        brain.submit("Type the secret words")
        _ = await waitUntil { events.saidDone() }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("sk-test-secret"))
        XCTAssertFalse(text.contains("secret words"))
        XCTAssertFalse(text.contains("Type the secret"))
        let records = text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        XCTAssertTrue(records.allSatisfy { $0["brain"] as? String == "live" })
        let names = Set(records.compactMap { $0["event"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["text_submitted", "request_sent", "command_ready", "command_executed"]))
        let typed = try XCTUnwrap(records.first { $0["name"] as? String == "type" && $0["event"] as? String == "command_executed" })
        XCTAssertEqual(typed["text_length"] as? Int, 12)
        XCTAssertNotNil(typed["changed_cells"])
        XCTAssertNotNil(typed["position"])
        XCTAssertNotNil(typed["stale"])
        try? FileManager.default.removeItem(atPath: folder)
    }
}
