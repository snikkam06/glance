import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The task's notes: what the model saw on earlier screens, kept for the rest of the task.
@MainActor final class MemoryTests: XCTestCase {
    /// Every request body the fake model received, decoded.
    final class Bodies: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[String: Any]] = []
        func add(_ request: URLRequest) {
            guard let data = request.httpBody, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            lock.withLock { items.append(body) }
        }
        var all: [[String: Any]] { lock.withLock { items } }

        /// The text of every input message in one request, images left out.
        func texts(_ index: Int) -> [String] {
            let input = all[index]["input"] as? [[String: Any]] ?? []
            return input.flatMap { message -> [String] in
                if let text = message["content"] as? String { return [text] }
                return (message["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            }
        }

        /// The notes block of one request, if it has one.
        func notes(_ index: Int) -> String? { texts(index).first { $0.hasPrefix("Your notes from earlier screens") } }
    }

    private func brain(lines: [[String]], frames: FakeFrames, sink: any InputSink = RecordingSink(), events: Collector,
                       options: LiveOptions = LiveOptions(), log: LiveRunLog? = nil,
                       beforeLines: (@Sendable (Int) -> Void)? = nil) -> (LiveBrain, Bodies) {
        let calls = Counter(), bodies = Bodies()
        let reader: LiveReader = { request, log, first, onLine in
            bodies.add(request)
            let call = calls.next()
            log?.write("request_sent")
            beforeLines?(call)
            first()
            for line in call <= lines.count ? lines[call - 1] : ["done"] { onLine(line) }
        }
        let brain = LiveBrain(options: options, key: "sk-test-secret", frames: frames, desktop: FakeDesktop(), sink: sink,
                              log: log, onEvent: { events.add($0) }, reader: reader)
        brain.start()
        return (brain, bodies)
    }

    private func answered(_ events: Collector) -> String? { events.events.last { $0.kind == .answered }?.note }

    // MARK: Switching without doing anything

    func testSwitchingAppsAgainAndAgainWithNothingDoneIsPointedOutOnce() async {
        let events = Collector(), app = ["open_app Notes", "wait 50"]
        let (brain, bodies) = brain(lines: [app, app, app, app, app, ["done"]], frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Copy the list into the note")
        _ = await waitUntil(5) { events.saidDone() }
        let told = (0..<bodies.all.count).map { bodies.texts($0).filter { $0.contains("switched between apps several times") }.count }
        XCTAssertEqual(told, [0, 0, 0, 0, 1, 1], "after the fourth switch, and once: the next request only still has it in its history")
    }

    func testANoteOrRealWorkInBetweenIsNoIdleSwitching() async {
        let events = Collector(), app = ["open_app Notes", "wait 50"]
        let (brain, bodies) = brain(lines: [app, app, app, ["note list has 3 items"] + app, app, app, app, ["done"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Copy the list into the note")
        _ = await waitUntil(5) { events.saidDone() }
        XCTAssertFalse((0..<bodies.all.count).contains { bodies.texts($0).contains { $0.contains("switched between apps several times") } })
    }

    // MARK: Ledger

    func testANoteTooLongIsCutAndOneThatDoesNotFitIsRefused() {
        var ledger = Ledger()
        XCTAssertEqual(ledger.note(String(repeating: "a", count: Ledger.noteLimit + 50)), .cut)
        XCTAssertEqual(ledger.notesLength, Ledger.noteLimit)
        while ledger.notesLength + Ledger.noteLimit <= Ledger.notesLimit { XCTAssertEqual(ledger.note(String(repeating: "b", count: Ledger.noteLimit)), .kept) }
        let before = ledger.notes
        XCTAssertEqual(ledger.note(String(repeating: "c", count: Ledger.noteLimit)), .full)
        XCTAssertEqual(ledger.notes, before, "A note that does not fit loses nothing older")
    }

    func testRewriteReplacesEveryNoteOnlyWhenItFits() {
        var ledger = Ledger()
        _ = ledger.note("one")
        _ = ledger.note("two")
        XCTAssertFalse(ledger.rewriteNotes(String(repeating: "x", count: Ledger.notesLimit + 1)))
        XCTAssertEqual(ledger.notes, ["one", "two"])
        XCTAssertTrue(ledger.rewriteNotes("one and two"))
        XCTAssertEqual(ledger.notes, ["one and two"])
    }

    func testTheBlockNumbersNotesAndWarnsWhenNearlyFull() throws {
        var ledger = Ledger()
        XCTAssertNil(ledger.notesBlock)
        _ = ledger.note("Intro: alpha")
        _ = ledger.note("Pricing: beta")
        let block = try XCTUnwrap(ledger.notesBlock)
        XCTAssertTrue(block.contains("1. Intro: alpha\n2. Pricing: beta"))
        XCTAssertFalse(block.contains("nearly full"))
        while ledger.notesLength < Ledger.notesWarning { _ = ledger.note(String(repeating: "z", count: 500)) }
        XCTAssertTrue(try XCTUnwrap(ledger.notesBlock).contains("nearly full"))
    }

    func testNotesAndAnswersKeepLineBreaks() throws {
        XCTAssertEqual(try Step(line: "note  §1: a\\nb  ").command, .note("§1: a\nb"))
        XCTAssertEqual(try Step(line: "answer Summary:\\n- one").command, .answer("Summary:\n- one", at: nil))
        XCTAssertEqual(try Step(line: "notes_rewrite all of it").command, .rewriteNotes("all of it"))
        XCTAssertThrowsError(try Step(line: "note"))
    }

    func testAnAnswerMayPointAtWhatItIsAbout() throws {
        XCTAssertEqual(try Step(line: "answer 640 400 The page covers alpha.").command,
                       .answer("The page covers alpha.", at: CGPoint(x: 640, y: 400)))
        XCTAssertEqual(try Step(line: "answer 3 apples cost $2").command, .answer("3 apples cost $2", at: nil))
        XCTAssertEqual(try Step(line: "answer Summary").command, .answer("Summary", at: nil))
    }

    func testTheAnswerPointGoesToTheScreenAndNumbersOutsideItStayText() async {
        let events = Collector()
        let (brain, _) = brain(lines: [["answer 100 60 About this chart."], ["answer 2024 2025 were record years."]],
                               frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("What does this chart show?")
        _ = await waitUntil { self.answered(events) != nil }
        let first = events.events.last { $0.kind == .answered }
        XCTAssertEqual(first?.note, "About this chart.")
        XCTAssertEqual(first?.point, CGPoint(x: 100, y: 60), "Image pixels become display points")
        brain.submit("Which years were records?")
        _ = await waitUntil { events.events.filter { $0.kind == .answered }.count == 2 }
        let second = events.events.last { $0.kind == .answered }
        XCTAssertEqual(second?.note, "2024 2025 were record years.")
        XCTAssertNil(second?.point)
    }

    // MARK: The loop

    func testNotesReachEveryLaterRequestAndTheAnswerEndsTheTask() async {
        let sink = RecordingSink(), events = Collector()
        let (brain, bodies) = brain(lines: [["note Intro: alpha", "scroll 100 60 down 10"],
                                            ["note Pricing: beta", "scroll 100 60 down 10"],
                                            ["answer The page covers alpha and beta."]],
                                    frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
        brain.submit("Summarize this page")
        let done = await waitUntil { self.answered(events) != nil }
        XCTAssertTrue(done)
        XCTAssertEqual(answered(events), "The page covers alpha and beta.")
        XCTAssertEqual(sink.actions.count, 2, "A note does not end the reply: the scroll after it ran")
        XCTAssertNil(bodies.notes(0))
        XCTAssertEqual(bodies.notes(1)?.contains("1. Intro: alpha"), true)
        XCTAssertEqual(bodies.notes(2)?.contains("1. Intro: alpha\n2. Pricing: beta"), true)
        // Right after the fixed instructions, so it stays in the prompt cache as it grows.
        let first = (bodies.all[2]["input"] as? [[String: Any]])?.first?["content"] as? String
        XCTAssertEqual(first?.hasPrefix("Your notes from earlier screens"), true)
    }

    /// The model should write \\n. If it breaks the line instead, what the note quotes must not act or end the task.
    func testTheRestOfANoteWithRealLineBreaksDoesNotRun() async {
        for quoted in ["- click 20 20", "* type hello", "1. key return", "- done", "  - click 20 20", "Then it says:"] {
            let sink = RecordingSink(), events = Collector()
            let (brain, bodies) = brain(lines: [["scroll 100 60 down 10", "note The page says:", quoted, "click 20 20", "key return"],
                                                ["answer Read"]],
                                        frames: FakeFrames(makeFrame(id: 1)), sink: sink, events: events)
            brain.submit("Summarize this page")
            _ = await waitUntil { self.answered(events) != nil }
            XCTAssertEqual(answered(events), "Read", quoted)
            XCTAssertEqual(sink.actions, [.scroll(CGPoint(x: 100, y: 60), lines: 10)], quoted)
            XCTAssertTrue(bodies.texts(1).contains { $0.contains("read like more of the note") }, quoted)
        }
    }

    func testCompactionPreservesTheSubjectAndLatestChange() {
        var ledger = Ledger()
        ledger.told("Edit the heading in the poster")
        for index in 1...9 { ledger.told("Use style \(index)") }
        for text in [ledger.summary, ledger.subject ?? ""] {
            XCTAssertTrue(text.contains("Edit the heading in the poster"))
            XCTAssertTrue(text.contains("Use style 9"))
            XCTAssertFalse(text.contains("Use style 1"))
        }
    }

    func testExplicitStopDropsPriorTaskContext() async throws {
        let events = Collector()
        let (brain, bodies) = brain(lines: [["wait 3000", "click 20 20"], ["done"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        defer { brain.shutdown() }
        brain.submit("Make the header orange")
        _ = await waitUntil { events.events.contains { $0.verb == "wait" } }
        brain.stopTask(.cancelled)
        _ = await waitUntil { !brain.isTaskOpen }
        brain.submit("Read the time")
        _ = await waitUntil { !brain.isTaskOpen }
        let last = try XCTUnwrap(bodies.all.indices.last)
        XCTAssertFalse(bodies.texts(last).joined().contains("header"))
        XCTAssertTrue(bodies.texts(last).contains("Instruction: Read the time"))
    }

    func testCorrectionAfterLongTaskStillHasItsOriginalSubject() async throws {
        let events = Collector()
        var options = LiveOptions()
        options.settle = 0
        let work = Array(repeating: ["scroll 100 60 down 10"], count: 8)
        let (brain, bodies) = brain(lines: work + [["done"], ["done"]], frames: FakeFrames(makeFrame(id: 1)),
                                    events: events, options: options)
        defer { brain.shutdown() }
        brain.submit("Make the header in the editor orange")
        _ = await waitUntil(5) { !brain.isTaskOpen }
        brain.submit("Actually make it blue")
        _ = await waitUntil { !brain.isTaskOpen }
        let last = try XCTUnwrap(bodies.all.indices.last)
        let text = bodies.texts(last).joined(separator: "\n")
        XCTAssertTrue(text.contains("Make the header in the editor orange"), text)
        XCTAssertTrue(text.contains("Actually make it blue"))
        XCTAssertTrue(text.contains("reference only"))
        XCTAssertNil(bodies.notes(last))
    }

    func testTheNextTaskStillKnowsTheAnswer() async {
        let events = Collector()
        let (brain, bodies) = brain(lines: [["answer One\\nTwo"], ["answer Because"]], frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Summarize this")
        _ = await waitUntil { self.answered(events) != nil && !brain.isTaskOpen }
        brain.submit("Why the second?")
        _ = await waitUntil { bodies.all.count >= 2 }
        XCTAssertTrue(bodies.texts(1).contains("answer One\\nTwo"))
    }

    func testANewTaskStartsWithoutNotes() async {
        let events = Collector()
        let (brain, bodies) = brain(lines: [["note Intro: alpha", "scroll 100 60 down 10"], ["answer alpha"], ["done"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Summarize this page")
        _ = await waitUntil { self.answered(events) != nil }
        brain.submit("Open the File menu")
        _ = await waitUntil { bodies.all.count >= 3 }
        XCTAssertNotNil(bodies.notes(1))
        XCTAssertNil(bodies.notes(2), "Notes belong to the task that wrote them")
    }

    func testNewWordsDuringTheTaskKeepTheNotes() async {
        let events = Collector()
        var brainRef: LiveBrain?
        let (brain, bodies) = brain(lines: [["note Intro: alpha", "scroll 100 60 down 10"], ["wait 3000"], ["answer alpha"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        brainRef = brain
        brain.submit("Summarize this page")
        _ = await waitUntil { events.events.contains { $0.verb == "wait" } }
        brainRef?.submit("Also note the refund policy")
        _ = await waitUntil { bodies.all.count >= 3 }
        XCTAssertEqual(bodies.notes(2)?.contains("1. Intro: alpha"), true)
        XCTAssertTrue(bodies.texts(2).contains("New words from the user: Also note the refund policy"))
    }

    func testAPauseAndContinueKeepTheNotes() async {
        let events = Collector()
        let (brain, bodies) = brain(lines: [["note Intro: alpha", "wait 3000"], ["answer alpha"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Summarize this page")
        _ = await waitUntil { events.events.contains { $0.verb == "wait" } }
        brain.stopTask(.takeoverClick)
        _ = await waitUntil { brain.canContinue }
        brain.continueTask()
        _ = await waitUntil { bodies.all.count >= 2 }
        XCTAssertEqual(bodies.notes(1)?.contains("1. Intro: alpha"), true)
    }

    func testStopForgetsTheNotes() async {
        let events = Collector()
        let (brain, bodies) = brain(lines: [["note Intro: alpha", "wait 3000"], ["done"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events)
        brain.submit("Summarize this page")
        _ = await waitUntil { events.events.contains { $0.verb == "wait" } }
        brain.stopTask(.cancelled)
        _ = await waitUntil { !brain.isTaskOpen }
        brain.submit("Summarize it again")
        _ = await waitUntil { bodies.all.count >= 2 }
        XCTAssertNil(bodies.notes(1))
    }

    func testATaskGoesOnForAsManyRequestsAsItNeeds() async {
        var options = LiveOptions()
        options.settle = 0
        let events = Collector()
        let (brain, bodies) = brain(lines: Array(repeating: ["scroll 100 60 down 10"], count: 100) + [["answer the end"]],
                                    frames: FakeFrames(makeFrame(id: 1)), events: events, options: options)
        brain.submit("Scroll to the end")
        let over = await waitUntil(30) { !brain.isTaskOpen && !bodies.all.isEmpty }
        XCTAssertTrue(over)
        XCTAssertEqual(answered(events), "the end")
        XCTAssertEqual(bodies.all.count, 101)
        XCTAssertFalse(events.kinds().contains(.failed))
    }

    func testTurnsThatWriteNotesGetMoreTurns() async {
        var options = LiveOptions()
        (options.maxTurns, options.maxTurnsWithNotes) = (3, 8)
        let reading = (1...5).map { ["note part \($0)", "scroll 100 60 down 10"] }
        let events = Collector()
        let (brain, _) = brain(lines: reading + [["answer five parts"]], frames: FakeFrames(makeFrame(id: 1)), events: events, options: options)
        brain.submit("Summarize this page")
        let done = await waitUntil { self.answered(events) != nil || events.kinds().contains(.failed) }
        XCTAssertTrue(done)
        XCTAssertEqual(answered(events), "five parts")
    }

    func testTurnsWithoutNotesKeepTheLimitThatWasSet() async {
        var options = LiveOptions()
        (options.maxTurns, options.maxTurnsWithNotes) = (3, 8)
        let scrolling = (1...5).map { _ in ["scroll 100 60 down 10"] }
        let events = Collector()
        let (brain, _) = brain(lines: scrolling + [["answer never"]], frames: FakeFrames(makeFrame(id: 1)), events: events, options: options)
        brain.submit("Summarize this page")
        let failed = await waitUntil { events.kinds().contains(.failed) }
        XCTAssertTrue(failed)
        XCTAssertEqual(events.events.last { $0.kind == .failed }?.reason, .maxTurns)
        XCTAssertNil(answered(events))
    }

    func testAScrollThatChangesNothingSaysSo() async {
        let still = [UInt8](repeating: 90, count: Signature.columns * Signature.rows)
        var moved = still
        for i in 0..<200 { moved[i] = 200 }
        let frames = FakeFrames(makeFrame(id: 1, signature: still))
        let events = Collector()
        let (brain, bodies) = brain(lines: [["scroll 100 60 down 10"], ["scroll 100 60 down 10"], ["answer end"]],
                                    frames: frames, events: events, beforeLines: { call in
            // The first scroll moves the page; the second one finds nothing more below.
            if call == 1 { frames.latest = makeFrame(id: 2, signature: moved) }
            if call == 2 { frames.latest = makeFrame(id: 3, signature: moved) }
        })
        brain.submit("Summarize this page")
        _ = await waitUntil { self.answered(events) != nil }
        let hint = "did not change after your last scroll"
        XCTAssertFalse(bodies.texts(1).contains { $0.contains(hint) })
        XCTAssertTrue(bodies.texts(2).contains { $0.contains(hint) })
    }

    func testTheLogHoldsOnlyTheLengthOfNotesAndAnswers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-log-\(UUID().uuidString)").path
        let log = try LiveRunLog(folder: folder)
        let events = Collector()
        let (brain, _) = brain(lines: [["note secret pricing detail", "scroll 100 60 down 10"], ["answer secret summary text"]],
                               frames: FakeFrames(makeFrame(id: 1)), events: events, log: log)
        brain.submit("Summarize this page")
        _ = await waitUntil { self.answered(events) != nil }
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("secret"))
        let records = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let note = try XCTUnwrap(records.first { $0["event"] as? String == "note_kept" })
        XCTAssertEqual(note["text_length"] as? Int, 21)
        XCTAssertEqual(note["notes_length"] as? Int, 21)
        let answer = try XCTUnwrap(records.first { $0["event"] as? String == "answer_given" })
        XCTAssertEqual(answer["text_length"] as? Int, 19)
        XCTAssertEqual(records.last { $0["event"] as? String == "task_ended" }?["outcome"] as? String, "finished")
        try? FileManager.default.removeItem(atPath: folder)
    }
}
