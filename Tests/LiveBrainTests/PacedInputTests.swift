import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// Paced input gives synthetic typing and pointer input a natural rhythm.
@MainActor final class PacedInputTests: XCTestCase {
    func testTakeoverDrainsPressAndLateReleaseCannotAffectNextPress() throws {
        final class Sink: PreparedInputSink, @unchecked Sendable {
            var releases = 0
            func perform(_ action: InputAction) throws { XCTFail() }
            func prepare(_ action: InputAction, destination: PointerDestination?) throws -> @Sendable () throws -> Void {
                { XCTFail() }
            }
            func checkListening() throws {}
            func preparePress(_ action: InputAction, destination: PointerDestination?) throws
                -> (@Sendable () throws -> PendingRelease)? {
                { PendingRelease(delay: 1) { self.releases += 1 } }
            }
        }
        let gate = LiveGate(), sink = Sink()
        XCTAssertTrue(gate.accept(gate.ticket))
        let first = try XCTUnwrap(gate.beginPress(.click(.zero, count: 1), run: gate.ticket, sink: sink,
                                                  revision: nil, destination: nil))
        XCTAssertNotNil(gate.takeOver(escape: true))
        XCTAssertEqual(sink.releases, 1)
        let next = try XCTUnwrap(gate.beginPress(.text("a"), run: gate.ticket, sink: sink,
                                                 revision: nil, destination: nil))
        gate.releasePress(first)
        XCTAssertEqual(sink.releases, 1)
        gate.close()
        gate.releasePress(next)
        XCTAssertEqual(sink.releases, 2)
    }

    func testDialogDuringInitialPauseBlocksFirstCharacterWithUnknownFocus() async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), gate = LiveGate()
        desktop.focused = LiveTarget()
        // Avoid a separate accessibility warm-up wait that could hide a misplaced typing pause.
        desktop.woken = [42]
        let frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                humanizeInput: true, typingDelayScale: 0.1)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: desktop.front?.pid, focus: nil)
        let dialog = Task { @MainActor in
            desktop.windowList.insert(WindowStamp(id: 2, pid: 42, bounds: desktop.displayRect, isOwn: false), at: 0)
        }
        let outcome = await executor.perform(try Step(line: "type a"), context)
        await dialog.value
        guard case .refused(_, _, .windowChanged, _) = outcome else { return XCTFail("Expected a changed window") }
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testSecondClickRequiresSameControl() async throws {
        for changed in [true, false] {
            let desktop = FakeDesktop(), sink = RecordingSink(), gate = LiveGate()
            let frame = makeFrame(id: 1), target = known("Open")
            desktop.targets = [target, changed ? known("Delete") : target]
            let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                    humanizeInput: true, typingDelayScale: 0)
            let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                      front: desktop.front?.pid, focus: desktop.focused.element)
            _ = await executor.perform(try Step(line: "click 70 35 double"), context)
            XCTAssertEqual(sink.actions.count, changed ? 1 : 2)
        }
    }

    func testHumanizedPiecesAreOneGraphemeAndPreserveLegacyBatches() {
        XCTAssertEqual(Executor.pieces(of: "ab c\n😃", humanized: true), ["a", "b", " ", "c", "\n", "😃"])
        XCTAssertEqual(Executor.pieces(of: "abcdefghij"), ["abcdefgh", "ij"])
    }

    func testHumanizedTypingSendsEachCharacterSeparatelyAndKeepsFocusChecks() async throws {
        let desktop = FakeDesktop()
        let sink = RecordingSink()
        let gate = LiveGate()
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(makeFrame(id: 1)),
                                humanizeInput: true, typingDelayScale: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1), windows: desktop.windowList,
                                  front: desktop.front?.pid, focus: desktop.focused.element)
        let outcome = await executor.perform(try Step(line: "type hello"), context)
        XCTAssertEqual(outcome.forModel, "sent")
        XCTAssertEqual(sink.actions, [.text("h"), .text("e"), .text("l"), .text("l"), .text("o")])
    }

    func testLongTypingOnlyDispatchesRequestedCharacters() async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), gate = LiveGate()
        let frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                humanizeInput: true, typingDelayScale: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: desktop.front?.pid, focus: desktop.focused.element)
        let text = String(repeating: "abc DEF! ", count: 12)
        let outcome = await executor.perform(try Step(line: "type " + text), context)
        XCTAssertTrue(outcome.ran)
        XCTAssertGreaterThan(sink.actions.count, text.count, "long passages include corrected typos")
        XCTAssertEqual(typedText(sink.actions), text)
    }

    func testStopDuringLongTypingLeavesOnlyTheSentPrefix() async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), gate = LiveGate()
        let frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                humanizeInput: true, typingDelayScale: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: desktop.front?.pid, focus: desktop.focused.element)
        let text = String(repeating: "abc DEF! ", count: 12)
        executor.didPost = { _ in
            if sink.actions.count == 60 { gate.advance(stop: true) }
        }
        let outcome = await executor.perform(try Step(line: "type " + text), context)
        XCTAssertFalse(outcome.ran)
        let field = typedText(sink.actions)
        XCTAssertFalse(field.isEmpty)
        // Stopping can interrupt between a mistyped key and its Backspace; otherwise the field is an exact prefix.
        let prefix = String(text.prefix(field.count))
        XCTAssertTrue(field == prefix || text.hasPrefix(String(field.dropLast())), "unexpected text: \(field)")
    }

    func testLongFormPlanCorrectsTyposAndNormalizesSpeed() {
        let pieces = Executor.pieces(of: String(repeating: "The quick brown fox jumps. ", count: 8), humanized: true)
        var typist = HumanTypist(seed: 11)
        let plan = typist.plan(pieces, wpm: 100)
        XCTAssertTrue(plan.steps.contains { if case .delete = $0.kind { return true } else { return false } })
        XCTAssertTrue(plan.steps.contains { step in
            if case .text = step.kind { return !step.countsAsTyped }
            return false
        })
        var field = ""
        for step in plan.steps {
            switch step.kind {
            case .text(let piece) where step.countsAsTyped: field += piece
            case .text(let wrong): field += wrong
            case .delete: field.removeLast()
            }
        }
        XCTAssertEqual(field, pieces.joined())
        let totalDwell = plan.steps.reduce(0) { $0 + 0.080 * $1.dwellScale }
        let totalGaps = plan.steps.dropLast().reduce(0) { $0 + $1.gap }
        let finalCount = Double(plan.steps.filter { $0.countsAsTyped }.count)
        XCTAssertEqual(finalCount * 12 / (totalDwell + totalGaps), 100, accuracy: 0.1)
    }

    func testWPMBudgetIncludesHoldsAndVariedPauses() {
        let pieces = Executor.pieces(of: String(repeating: "Some words. ", count: 50), humanized: true)
        for rate in [30, 65, 100, 180, 240] {
            var typist = HumanTypist(seed: 42)
            let plan = typist.schedule(pieces, wpm: rate)
            let duration = plan.gaps.reduce(0, +) + Double(pieces.count) * 0.080 * plan.scale
            XCTAssertEqual(Double(pieces.count) * 12 / duration, Double(rate), accuracy: 0.001)
            XCTAssertEqual(plan.gaps.count, pieces.count - 1)
            XCTAssertTrue(plan.gaps.allSatisfy { $0 > 0 })
            XCTAssertGreaterThan(plan.gaps[10], plan.gaps[0])
        }
        XCTAssertEqual(CompatibilitySettings.boundedWPM(-1), 30)
        XCTAssertEqual(CompatibilitySettings.boundedWPM(999), 240)
    }

    func testLongPassageChunksKeepEscapesAndNeverBecomeCommands() throws {
        let prefix = String(repeating: "é", count: 899)
        let suffix = "key return  " + String(repeating: "🌱", count: 1200) + " "
        let line = "type " + prefix + "\\n" + suffix
        let lines = Step.typingLines(line, remaining: 3)
        XCTAssertEqual(lines.count, 3)
        let bodies = try lines.map { part -> String in
            XCTAssertLessThanOrEqual(part.count, 905)
            guard case .type(let text) = try Step(line: part).command else { throw Rejection.invalid }
            return text
        }
        XCTAssertEqual(bodies.joined(), prefix + "\n" + suffix)
        XCTAssertEqual(Step.typingLines(line, remaining: 2), [line])
        XCTAssertThrowsError(try Step(line: line))
        XCTAssertEqual(Step.typingLines("note " + line, remaining: 6), ["note " + line])
    }

    func testHumanTypistVariesRhythmAndIsDeterministicForASeed() {
        var first = HumanTypist(seed: 42), second = HumanTypist(seed: 42)
        var delays: [Double] = []
        for _ in 0..<30 {
            let delay = first.flight(after: "a")
            XCTAssertEqual(delay, second.flight(after: "a"))
            delays.append(delay)
        }
        XCTAssertTrue(delays.allSatisfy { $0 > 0 })
        XCTAssertGreaterThan(Set(delays.map { Int(($0 * 1000).rounded()) }).count, 5, "rhythm is not a fixed interval")

        var typist = HumanTypist(seed: 7)
        let letter = typist.flight(after: "a")
        var afterSentence = HumanTypist(seed: 7)
        _ = afterSentence.flight(after: "a")
        XCTAssertGreaterThan(afterSentence.initialPause(), 0.15)
        XCTAssertGreaterThan(letter, 0)
    }
}

private func typedText(_ actions: [InputAction]) -> String {
    var field = ""
    for action in actions {
        switch action {
        case .text(let piece): field += piece
        case .key(let chord) where chord.key == "delete": if !field.isEmpty { field.removeLast() }
        case .key(let chord) where chord.key == "return": field += "\n"
        case .key(let chord) where chord.key == "tab": field += "\t"
        default: XCTFail("unexpected action \(action)")
        }
    }
    return field
}
