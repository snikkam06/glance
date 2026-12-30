import CoreGraphics
import Providers
import XCTest
import SkySteerCore
@testable import LiveBrain

/// A task goes on by itself where it used to wait for Continue, within a budget, and never sends the same input twice.
/// The model is scripted: past the end of a script it writes finish unverified, so nothing here ends as done by luck.
@MainActor final class RecoveryTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [[String: Any]] = []
        func add(_ request: URLRequest) -> Int {
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            return lock.withLock { bodies.append(body); return bodies.count }
        }
        var count: Int { lock.withLock { bodies.count } }
        func effort(_ index: Int) -> String? { lock.withLock { (bodies[index]["reasoning"] as? [String: Any])?["effort"] as? String } }
        func text(_ index: Int) -> String {
            lock.withLock { bodies[index]["input"] as? [[String: Any]] ?? [] }.compactMap { $0["content"] as? String }.joined(separator: "\n")
        }
    }

    /// A part of the screen, away from every target, has `level`. Enough for a real change, too little for another page.
    private nonisolated static func screen(_ id: Int, _ level: Int) -> LiveFrame {
        let cells = Signature.columns * Signature.rows
        return makeFrame(id: id, signature: [UInt8](repeating: UInt8(level % 256), count: 40) + [UInt8](repeating: 100, count: cells - 40))
    }

    /// A button of its own every 40 pixels.
    private static func button(at point: CGPoint) -> LiveTarget {
        known("Open", object: "\(Int(point.x / 40)) \(Int(point.y / 40))" as NSString)
    }

    private let server = Server(), events = Collector(), sink = RecordingSink(), desktop = FakeDesktop()
    private let frames = FakeFrames(screen(1, 100))

    private func start(_ replies: [[String]], recovers: Bool = true, humanized: Bool = false, live: Bool = false, adaptive: Bool = false, patience: Double = 0.02,
                       sink: (any InputSink)? = nil, frames: (any LiveFrameSource)? = nil,
                       before: @escaping @Sendable (Int) async throws -> Void = { _ in }) -> LiveBrain {
        let (server, events) = (server, events)
        if desktop.targetAt == nil { desktop.targetAt = Self.button }
        var options = LiveOptions()
        (options.settle, options.liveMode, options.adaptiveReasoning, options.patience) = (10, live, adaptive, patience)
        options.recovers = recovers
        options.humanizeInput = humanized
        let brain = LiveBrain(options: options, key: "k", frames: frames ?? self.frames, desktop: desktop, sink: sink ?? self.sink, log: nil,
                              onEvent: { events.add($0) }, reader: { request, _, first, line in
            let call = server.add(request)
            first()
            try await before(call)
            for text in call <= replies.count ? replies[call - 1] : ["finish unverified"] { line(text) }
        })
        brain.start()
        return brain
    }

    private var ends: [LabEvent] {
        events.events.filter { [.finished, .finishedWithoutAction, .finishedUnverified, .asked, .answered, .failed, .stopped].contains($0.kind) }
    }
    private var recoveries: Int { events.kinds().filter { $0 == .recovering }.count }
    private func run(_ brain: LiveBrain, _ words: String = "Send the report", line: UInt = #line) async {
        brain.submit(words)
        await ended(brain, line: line)
    }
    private func ended(_ brain: LiveBrain, _ count: Int = 1, line: UInt = #line) async {
        let ok = await waitUntil(8) { self.ends.count >= count && !brain.isTaskOpen }
        XCTAssertTrue(ok, "\(events.kinds())", line: line)
    }
    private func change(_ call: Int, _ level: Int) -> @Sendable (Int) -> Void {
        { [frames] in if $0 == call { frames.latest = Self.screen($0 + 1, level) } }
    }

    // MARK: Going on

    func testStuckGoesOnWithoutContinue() async {
        let brain = start([["finish stuck"], ["finish stuck"], ["click 100 60"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(recoveries, 2)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(server.text(1).contains("nobody is at the Mac to help"))
    }

    func testRecoveryKeepsNaturalTyping() async {
        desktop.focused = known("", role: "AXTextArea")
        let brain = start([["finish stuck"], ["type abc"], ["done"]], humanized: true)
        await run(brain)
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(sink.actions, [.text("a"), .text("b"), .text("c")])
        XCTAssertEqual(ends.map(\.kind), [.finished])
    }

    func testOffKeepsWaitingForContinue() async {
        let brain = start([["click 20 20"], ["finish unverified"], ["click 100 60"]], recovers: false)
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(server.count, 2)
        XCTAssertEqual(recoveries, 0)
        XCTAssertTrue(brain.canContinue)
    }

    func testAnUnclearResultStillLetsAMissingStepRun() async {
        let brain = start([["click 20 20"], ["finish unverified the title is missing"], ["click 100 60"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertFalse(server.text(2).contains("“the title is missing”"), "a remark may quote the screen, so it is not repeated as an instruction")
    }

    func testNothingDoneIsNotAnEnding() async {
        let brain = start([["finish unverified"], ["click 100 60"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertTrue(server.text(1).contains("before anything was done"))
    }

    func testRepliesWithoutACommandGetAnotherRound() async {
        let brain = start([["I will help"], [], ["Sure"], ["click 100 60"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
    }

    func testARefusedDoneLooksAgainAndThenCounts() async {
        desktop.focused = known("", role: "AXTextField", pid: 7)
        await run(start([["key down"], ["done"], ["done Already sent"]]))
        XCTAssertEqual(ends.map(\.kind), [.finishedWithoutAction])
        XCTAssertEqual(recoveries, 1)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testWaitingGoesOnWhenTheScreenChanges() async {
        let frames = frames
        let brain = start(Array(repeating: ["wait 1"], count: 5) + [["click 100 60"], ["done"]], patience: 1) { call in
            if call == 7 { frames.latest = Self.screen(9, 50) }
        }
        brain.submit("Wait for the export, then open it")
        let waiting = await waitUntil(8) { self.recoveries == 1 }
        XCTAssertTrue(waiting)
        XCTAssertEqual(events.events.last?.note, "Waiting for the screen to change.")
        XCTAssertEqual(server.count, 5, "the wait costs no request")
        frames.latest = Self.screen(8, 200)
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(server.count, 7)
    }

    func testAdaptivePlanningThatLeadsNowhereGoesOn() async {
        let brain = start([["plan_task"], ["click 20 20"], ["click 100 60"], ["done"], ["done"]], adaptive: true)
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions.count, 1, "the input written during planning never ran")
    }

    // MARK: Never twice

    func testTheSameInputNeverRunsAgainAfterAnUnclearResult() async {
        // Nearby, as a double click, and by the keyboard: all of them could send the message a second time.
        for again in ["click 23 18", "click 20 20 double", "key return", "key cmd+return"] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            let brain = start(Array(repeating: [], count: calls) + [["click 20 20", "done"], ["finish unverified"], [again], [again], [again]])
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, again)
            XCTAssertEqual(sink.actions.count, sent + 1, again)
            XCTAssertTrue(server.text(calls + 3).contains("not run, because it may already have had its effect"), again)
            XCTAssertTrue(brain.canContinue)
            brain.shutdown()
        }
    }

    func testReturnAfterTextIsAStepOfItsOwn() async {
        desktop.texts = [desktop.focused.element!: "hello"]
        let brain = start([["type hello"], ["finish unverified not sent yet"], ["key return"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions, [.text("hello"), .key(KeyChord("return")!)])
    }

    func testAnEarlierInputStaysHeldAfterHarmlessOnes() async {
        let brain = start([["click 20 20"], ["scroll 100 60 down 3"], ["finish unverified"], ["scroll 100 60 up 3"], ["click 20 20"], ["click 20 20"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.filter { if case .click = $0 { return true } else { return false } }.count, 1)
    }

    func testScrollingToLookForTheResultDoesNotReleaseIt() async {
        let change = change(3, 200)
        let brain = start([["click 20 20"], ["finish unverified"], ["scroll 100 60 down 3"], ["click 20 20"], ["key return"]]) { change($0) }
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.filter { if case .scroll = $0 { return false } else { return true } }, [.click(CGPoint(x: 20, y: 20), count: 1)])
    }

    func testStuckDuringTheFinalCheckIsStillAnUnclearResult() async {
        let brain = start([["click 20 20", "done"], ["finish stuck"], ["click 20 20"], ["click 20 20"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertTrue(server.text(2).contains("never do it again, by any means"))
    }

    func testStuckDuringAnAdaptiveReviewIsStillAnUnclearResult() async {
        let brain = start([["click 20 20"], ["finish unverified"], ["finish stuck"], ["click 22 21"], ["click 20 20"]], adaptive: true)
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testOtherTroubleOrLookingAroundDoesNotTurnAnUnclearResultIntoDone() async {
        for between in ["finish stuck", "move 50 50", "scroll 100 60 down 3"] {
            let (calls, before) = (server.count, ends.count)
            let brain = start(Array(repeating: [], count: calls) + [["click 20 20"], ["finish unverified"], [between], ["done"]])
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, between)
            brain.shutdown()
        }
    }

    func testContinueReleasesWhatWasHeldAndStillRemembersIt() async {
        let brain = start([["click 20 20"], ["finish unverified"], ["finish unverified"],
                           ["click 20 20"], ["finish unverified"], ["click 20 20"], ["click 20 20"]])
        await run(brain)
        XCTAssertEqual(sink.actions.count, 1)
        // The user looked, and it had not worked.
        brain.continueTask()
        await ended(brain, 2)
        XCTAssertEqual(sink.actions.count, 2, "once for the user's Continue, and not again after the next unclear result")
        XCTAssertEqual(ends.last?.kind, .finishedUnverified)
    }

    func testAButtonAfterAnUnclearReturnIsAskedForTwice() async {
        let brain = start([["key return"], ["finish unverified"], ["click 100 60"], ["click 100 60"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(server.count, 5, "the first click only brought the warning")
        XCTAssertEqual(sink.actions, [.key(KeyChord("return")!), .click(CGPoint(x: 100, y: 60), count: 1)])
    }

    func testTheIconOfAButtonAndAnUnknownTargetAreAskedForTwiceToo() async {
        let button = ElementRef(pid: 42, role: "AXButton", object: NSObject())
        for (target, asks) in [(known("", role: "AXImage", parents: [button]), true), (LiveTarget(pid: 42), true),
                               (known("", role: "AXTextField"), false)] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            desktop.targetAt = { _ in target }
            let brain = start(Array(repeating: [], count: calls) + [["key return"], ["finish unverified"], ["click 100 60"], ["ask_user Go on?"]])
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(sink.actions.count - sent, asks ? 1 : 2)
            XCTAssertEqual(server.text(calls + 3).contains("not run, because it may already have had its effect"), asks)
            brain.shutdown()
        }
    }

    func testAButtonIsAskedForAlsoWhenReturnWasWithheldBefore() async {
        let brain = start([["key return"], ["finish unverified"], ["key return"], ["click 100 60"], ["click 100 60"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions, [.key(KeyChord("return")!)])
    }

    func testAWideButtonIsTheSameButtonAtItsOtherEnd() async {
        let button = ElementRef(pid: 42, role: "AXButton", object: NSObject())
        desktop.targetAt = { $0.y < 40 ? known("Send", role: "AXStaticText", parents: [button]) : Self.button(at: $0) }
        let brain = start([["click 20 20"], ["finish unverified"], ["click 150 20"], ["click 150 20"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testAReviewThatGoesOffTrackHoldsBackWhatCameBeforeIt() async {
        for again in ["click 20 20", "click 24 25"] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            let brain = start(Array(repeating: [], count: calls) + [["plan_task"], ["task_brief Send it once"], ["click 20 20"], ["review_task"],
                                                                    [again], [again], [again], [again], [again]], adaptive: true)
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(sink.actions.count, sent + 1, again)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, again)
            brain.shutdown()
        }
    }

    func testAnotherCheckOfTheSameScreenDoesNotTurnAnUnclearResultIntoDone() async {
        let brain = start([["click 20 20"], ["finish unverified no sign of it"], ["scroll 100 60 down 3", "done"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(ends.last?.note, "no sign of it")

        let calls = server.count
        let planned = start(Array(repeating: [], count: calls) + [["plan_task"], ["task_brief Send it once"], ["click 20 20"], ["finish unverified"],
                                                                  ["finish unverified"], ["done"], ["done"]], adaptive: true)
        planned.submit("Send it")
        await ended(planned, 2)
        XCTAssertEqual(ends.last?.kind, .finishedUnverified)
        XCTAssertEqual(server.count, calls + 7)
    }

    /// Every way to write input that would have the same effect again, checked without a task around it.
    func testTheSameEffectIsRecognizedHoweverItIsWritten() throws {
        let button = ElementRef(pid: 42, role: "AXButton", object: NSObject()), frame = Self.screen(1, 100), other = Self.screen(2, 200)
        func command(_ line: String) throws -> LiveCommand {
            try Step(line: line, coordinates: .pixels, imageSize: CGSize(width: 200, height: 120)).command
        }
        func check(_ sent: [String], then line: String, after steps: [String] = [], on screen: LiveFrame? = nil,
                   target: LiveTarget = known("", role: "AXGroup"), from: LiveFrame? = nil) throws -> UncertainInput.Verdict {
            var input = UncertainInput()
            for sent in sent {
                let clicked = known("", role: "AXImage", parents: [button])
                _ = input.sent(try command(sent), on: [from ?? frame], target: sent.hasPrefix("click 20 20") ? clicked : nil)
            }
            input.endTurn()
            input.hold(on: frame)
            input.sees(frame)
            for step in steps { _ = input.sent(try command(step), on: [screen ?? frame], target: nil) }
            input.endTurn()
            return input.check(try command(line), on: screen ?? frame) { target }
        }
        for (sent, again) in [(["type hello", "key return"], "type hello\\n"), (["type hello\\n"], "type hello"), (["type hello\\n"], "key return"),
                              (["type hello\\n"], "type \\n"), (["key return"], "type \\n"), (["key return"], "key cmd+return"),
                              (["click 20 20"], "hold 24 18"), (["click 20 20"], "drag 20 20 22 22"), (["click 20 20"], "key space"),
                              (["click 20 20"], "key return"), (["hold 20 20", "release 20 20"], "click 20 20 double"),
                              (["key cmd+shift+d"], "key cmd+shift+d"), (["key cmd+n"], "key cmd+n"), (["key space"], "key space"),
                              (["drag 20 20 90 90"], "drag 22 19 91 90"), (["click 20 20", "key cmd+s"], "click 20 20")] {
            XCTAssertEqual(try check(sent, then: again), .withheld, "\(sent) \(again)")
        }
        XCTAssertEqual(try check(["click 20 20"], then: "click 150 20", target: known("Send", role: "AXImage", parents: [button])), .withheld)
        // Send may do what the Return did, or be the next step.
        XCTAssertEqual(try check(["type hello\\n"], then: "click 150 20", target: known("Send")), .ask)
        XCTAssertEqual(try check(["key return", "click 20 20"], then: "click 150 20", target: known("Send")), .ask)
        XCTAssertEqual(try check(["key return"], then: "click 150 20", target: LiveTarget()), .ask)
        XCTAssertEqual(try check(["click 20 20"], then: "click 20 20", after: ["type more"]), .ask)

        for (sent, next) in [(["type hello"], "key return"), (["type hello"], "type world"), (["click 20 20"], "click 20 20 right"),
                             (["click 20 20"], "click 60 20"), (["key return"], "click 150 20"), (["scroll 20 20 down 3"], "scroll 20 20 down 3"),
                             (["key cmd+f"], "key cmd+f"), (["key down"], "key down"), (["key cmd+shift+bracketleft"], "key cmd+shift+bracketleft"),
                             (["open_app Mail"], "open_app Mail"), (["hold 20 20"], "release 20 20"), (["click 20 20"], "drag 20 20 90 90")] {
            XCTAssertEqual(try check(sent, then: next), .clear, "\(sent) \(next)")
        }
        XCTAssertEqual(try check(["click 20 20"], then: "key return", after: ["type foo"]), .clear, "Return is for the new text")
        XCTAssertEqual(try check(["click 20 20"], then: "click 20 20", after: ["click 150 60"], on: other), .clear, "another page")
        XCTAssertEqual(try check(["click 20 20"], then: "click 20 20", after: ["scroll 20 20 down 3"], on: other), .withheld, "looking is no step")
        XCTAssertEqual(try check(["click 20 20"], then: "click 20 20", after: ["click 150 60"], on: other, from: other), .withheld,
                       "closing a dialog led back to where it was sent")
        // Add, name, Save, and the next Add; or the button for text that was already there.
        XCTAssertEqual(try check(["click 20 20", "type milk", "click 150 60"], then: "click 20 20"), .ask)
        XCTAssertEqual(try check(["key cmd+n", "type milk", "key cmd+s"], then: "key cmd+n"), .ask)
        XCTAssertEqual(try check(["type milk", "click 20 20", "type eggs"], then: "click 20 20"), .ask)
        XCTAssertEqual(try check(["click 20 20", "type milk", "click 150 60"], then: "click 150 60"), .withheld)
        let field = known("", role: "AXStaticText", parents: [ElementRef(pid: 42, role: "AXTextArea", object: NSObject())])
        XCTAssertEqual(try check(["click 20 20", "key return"], then: "click 20 20", target: field), .clear, "only moves the keyboard")
    }

    func testALineBreakInTextCountsAsReturn() async {
        desktop.focused = known("", role: "AXTextArea")
        desktop.texts = [desktop.focused.element!: "hello"]
        for (first, again) in [([["type hello"], ["key return"]], "type hello\\n"), ([["type hello\\n"]], "key return")] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            let brain = start(Array(repeating: [], count: calls) + first + [["finish unverified"], [again], [again]])
            brain.submit("Say hello")
            await ended(brain, before + 1)
            XCTAssertEqual(ends.last?.kind, .finishedUnverified, again)
            XCTAssertEqual(Array(sink.actions.dropFirst(sent)), [.text("hello"), .key(KeyChord("return")!)], again)
            brain.shutdown()
        }
    }

    func testAScreenThatChangedByItselfDoesNotReleaseIt() async {
        let change = change(2, 200)
        let brain = start([["click 20 20"], ["finish unverified"], ["click 100 60"], ["click 20 20"], ["click 20 20"]]) { change($0) }
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1), .click(CGPoint(x: 100, y: 60), count: 1)])
    }

    func testAFixAfterAnAdaptiveReviewDoesNotRepeatTheUnclearStep() async {
        let brain = start([["click 20 20"], ["finish unverified"], ["refine_task The message is not in the list"], ["click 23 21"], ["click 23 21"],
                           ["click 23 21"], ["click 23 21"], ["click 23 21"]], adaptive: true)
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testDoneOnAnyScreenThatWasUnclearIsNotTakenAtItsWord() async {
        let (there, back) = (change(3, 200), change(5, 100))
        let brain = start([["click 20 20"], ["finish unverified"], ["scroll 100 60 down 3"], ["finish unverified"], ["scroll 100 60 up 3"], ["done"]]) {
            there($0)
            back($0)
        }
        await run(brain)
        XCTAssertEqual(recoveries, 2)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
    }

    func testClosingADialogDoesNotReleaseWhatWasSentBeforeIt() async {
        let (opens, closes) = (change(1, 200), change(3, 100))
        let brain = start([["click 20 20"], ["finish unverified"], ["click 100 60"], ["click 20 20"], ["click 20 20"]]) {
            opens($0)
            closes($0)
        }
        await run(brain, "Place the order")
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(sink.actions.filter { $0 == .click(CGPoint(x: 20, y: 20), count: 1) }.count, 1)
    }

    // MARK: No false alarm

    func testAFieldMayBeClickedAgainForTheNextText() async {
        let field = desktop.focused, button = known("Send")
        desktop.targetAt = { $0.y > 40 ? field : button }
        desktop.texts = [field.element!: "hi free?"]
        for adaptive in [false, true] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            let check = adaptive ? [["finish unverified"], ["refine_task The question is missing"]] : [["finish unverified"]]
            let brain = start(Array(repeating: [], count: calls) + [["click 100 60", "type hi"], ["key return"]] + check
                              + [["click 100 60", "type free?"], ["key return"], ["ask_user Go on?"], ["ask_user Go on?"]], adaptive: adaptive)
            brain.submit("Tell Bob hi, then ask when he is free")
            await ended(brain, before + 1)
            XCTAssertEqual(ends.last?.kind, .asked)
            XCTAssertEqual(sink.actions.dropFirst(sent).filter { $0 == .key(KeyChord("return")!) }.count, 2)
            // With adaptive reasoning the optional goal check is one more request.
            XCTAssertFalse((calls..<server.count).contains { server.text($0).contains("not run, because it may") }, "nothing was asked for twice")
            brain.shutdown()
        }
    }

    func testAShortcutCanBeTheMissingStep() async {
        let brain = start([["type hello"], ["finish unverified not saved yet"], ["key cmd+s", "done"], ["done"]])
        await run(brain, "Write hello and save")
        XCTAssertEqual(ends.map(\.kind), [.finished])
    }

    func testNewTextMayBeSubmittedAfterAnUnclearClick() async {
        desktop.texts = [desktop.focused.element!: "foo"]
        let brain = start([["click 20 20"], ["finish unverified"], ["type foo"], ["key return"], ["done"]])
        await run(brain, "Search for foo")
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions.suffix(2), [.text("foo"), .key(KeyChord("return")!)])
        XCTAssertEqual(server.count, 5)
    }

    func testTheSameButtonForNewTextIsAskedForTwice() async {
        let brain = start([["click 20 20"], ["finish unverified"], ["type foo"], ["click 20 20"], ["click 20 20"], ["ask_user Go on?"]])
        await run(brain, "Send hello, then foo")
        XCTAssertEqual(ends.map(\.kind), [.asked])
        XCTAssertTrue(server.text(4).contains("If this is that separate step, write it again."))
        XCTAssertEqual(sink.actions.count, 3)
    }

    func testAdaptiveReasoningMayScrollOnAfterAStepThatLedNowhere() async {
        let scroll = "scroll 100 60 down 5"
        let brain = start([[scroll], ["plan_task"], [scroll], [scroll], [scroll], ["ask_user Go on?"]], adaptive: true)
        await run(brain, "Read the page")
        XCTAssertEqual(ends.map(\.kind), [.asked])
        XCTAssertEqual(sink.actions.count, 3, "only the one written during planning did not run")

        let calls = server.count
        let other = start(Array(repeating: [], count: calls) + [[scroll], ["finish unverified"], ["finish unverified"], [scroll], ["ask_user Go on?"]],
                          adaptive: true)
        other.submit("Read the page")
        await ended(other, 2)
        XCTAssertEqual(ends.last?.kind, .asked)
        XCTAssertEqual(sink.actions.count, 5)
    }

    func testNewWordsMayAskForTheSameInputAgain() async {
        let brain = start([["type hello"], ["finish unverified"], ["finish unverified"], ["type hello"], ["finish unverified"]])
        await run(brain)
        XCTAssertEqual(sink.actions, [.text("hello")])
        brain.submit("Once more, please")
        await ended(brain, 2)
        XCTAssertEqual(sink.actions, [.text("hello"), .text("hello")])
    }

    func testDoneNeedsNewEvidenceAfterAnUnclearResult() async {
        let brain = start([["click 20 20"], ["finish unverified no sign of it"], ["done"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finishedUnverified])
        XCTAssertEqual(ends.last?.note, "no sign of it")

        let calls = server.count, change = change(calls + 2, 200)
        let other = start(Array(repeating: [], count: calls) + [["click 20 20"], ["finish unverified"], ["done"]]) { change($0) }
        other.submit("Send it")
        await ended(other, 2)
        XCTAssertEqual(ends.last?.kind, .finished, "the confirmation came late")
    }

    // MARK: Limits

    func testAnImpossibleTaskStillEnds() async {
        let brain = start(Array(repeating: ["finish stuck no such file"], count: 30))
        await run(brain)
        XCTAssertEqual(server.count, 1 + Recovery.most)
        XCTAssertEqual(ends.map(\.reason), [.stuck])
        XCTAssertEqual(ends.last?.note, "no such file")
        XCTAssertTrue(brain.canContinue)
        XCTAssertTrue(server.text(Recovery.most).contains("This is the last try"))
    }

    func testAScreenThatKeepsChangingDoesNotRefillTheBudgetForever() async {
        let frames = frames
        let brain = start(Array(repeating: [["click 20 20"], ["finish stuck"]], count: 60).flatMap { $0 }) { call in
            frames.latest = Self.screen(call + 1, call * 37)
        }
        await run(brain)
        XCTAssertEqual(ends.map(\.reason), [.stuck])
        XCTAssertLessThanOrEqual(recoveries, Recovery.mostPerTask)
    }

    func testLookingWithoutActingEnds() async {
        let brain = start(Array(repeating: ["inspect"], count: 200))
        await run(brain)
        XCTAssertEqual(ends.map(\.reason), [.stuck])
        XCTAssertLessThan(server.count, 40)
    }

    func testEffortReturnsToTheUsersChoiceAfterProgress() async {
        let frames = frames
        let brain = start([["finish stuck"], ["click 100 60"], ["click 20 20"], ["done"]]) { call in
            if call > 1 { frames.latest = Self.screen(call + 1, 110 + call * 30) }
        }
        await run(brain)
        XCTAssertEqual((0..<3).map { server.effort($0) }, ["low", "medium", "low"])
    }

    func testAdaptiveReasoningThinksHarderAtEveryStuckAttempt() async {
        let brain = start(Array(repeating: ["finish stuck"], count: 9), adaptive: true)
        await run(brain)
        XCTAssertEqual((0..<server.count).map { server.effort($0) }, ["low", "high", "high", "high"])
    }

    func testNewWordsStartWithTheirOwnEffortAndPatience() async {
        final class Box: @unchecked Sendable { @MainActor var brain: LiveBrain? }
        let box = Box()
        let brain = start([["finish stuck"]] + Array(repeating: ["inspect"], count: 8) + [["click 100 60"], ["ask_user Go on?"]]) { call in
            if call == 8 { await MainActor.run { box.brain?.submit("Use the other file") } }
        }
        box.brain = brain
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.asked])
        XCTAssertEqual(recoveries, 1, "looking before the new words does not count against them")
        XCTAssertEqual(server.effort(7), "medium")
        XCTAssertEqual(server.effort(8), "low")
        XCTAssertTrue(server.text(8).contains("New words from the user: Use the other file"))
    }

    // MARK: What stays with the user

    func testAPasswordFieldIsNeverGotAround() async {
        desktop.targets = [known("Password", role: "AXTextField", isPassword: true)]
        desktop.focused = known("Password", role: "AXTextField", isPassword: true)
        let brain = start([["type secret"], ["finish stuck"], ["click 100 60"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.reason), [.stuck])
        XCTAssertEqual(server.count, 2)
        XCTAssertEqual(recoveries, 0)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testSecureInputAndBlockedAppsWaitForTheUser() async {
        desktop.secureInput = true
        await run(start([["finish stuck"]]))
        desktop.secureInput = false
        desktop.front = (42, "com.apple.keychainaccess")
        XCTAssertTrue(LiveHardLines.isBlocked(bundleID: "com.apple.keychainaccess"))
        let calls = server.count, brain = start(Array(repeating: [], count: calls) + [["finish stuck"]])
        brain.submit("Go on")
        await ended(brain, 2)
        XCTAssertEqual(recoveries, 0)
    }

    func testAQuestionWaits() async {
        await run(start([["ask_user Which one?"]]))
        XCTAssertEqual(ends.map(\.kind), [.asked])
        XCTAssertEqual(recoveries, 0)
    }

    func testALostMonitorIsFinal() async {
        let monitored = MonitoredSink()
        monitored.listening = false
        await run(start([["click 20 20"]], sink: monitored))
        XCTAssertEqual(ends.last?.reason, .listeningLost)
        XCTAssertEqual(recoveries, 0)
    }

    func testEscAndNewWordsEndTheWaitAtOnce() async {
        let brain = start([["finish stuck"], ["finish stuck"], ["finish stuck"]], patience: 60)
        brain.submit("Send the report")
        _ = await waitUntil { self.recoveries == 2 }
        brain.stopTask(.takeoverEscape)
        let closed = await waitUntil(1) { !brain.isTaskOpen }
        XCTAssertTrue(closed)
        XCTAssertEqual(ends.map(\.reason), [.takeoverEscape])
        let calls = server.count
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(server.count, calls, "a stopped task stays stopped")

        brain.continueTask()
        // The third script line, and the one after it: only the second wait is long.
        _ = await waitUntil { self.recoveries == 4 }
        brain.submit("Use the other file")
        let next = await waitUntil(1) { self.server.count > calls + 2 }
        XCTAssertTrue(next)
        XCTAssertTrue(server.text(server.count - 1).contains("New words from the user: Use the other file"))
        brain.shutdown()
    }

    func testOnlyTheUsersWordsDropATask() async {
        let brain = start([["scroll 100 60 down 3"], ["scroll 100 60 down 3"], ["scroll 100 60 down 3"], ["cancel_current_task"], ["ask_user Which one?"]])
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.asked])
        XCTAssertTrue(server.text(4).contains("the user has not asked to stop"))
        let calls = server.count
        let other = start(Array(repeating: [], count: calls) + [["cancel_current_task"]])
        other.submit("Never mind")
        await ended(other, 2)
        XCTAssertEqual(ends.last?.reason, .cancelledByUser)

        // Requests that failed in between are no replies.
        let more = server.count
        let third = start(Array(repeating: [], count: more + 3) + [["cancel_current_task"]]) { if $0 <= more + 3 { throw ProviderError.network } }
        third.submit("Never mind")
        await ended(third, 3)
        XCTAssertEqual(ends.last?.reason, .cancelledByUser)
    }

    // MARK: A capture that stalls

    /// Checks of the screen stop until the test lets them go on.
    private final class Stalling: LiveFrameSource, @unchecked Sendable {
        private let lock = NSLock(), frame: LiveFrame
        private var stoppedAt: Double? = nowMs()
        init(applicationPID: Int32? = nil) { frame = makeFrame(id: 1, applicationPID: applicationPID) }
        var latest: LiveFrame? { frame }
        var checkedAt: Double { lock.withLock { stoppedAt ?? nowMs() } }
        func goOn() { lock.withLock { stoppedAt = nil } }
    }

    func testAShortStallDoesNotEndTheTask() async {
        let source = Stalling()
        let brain = start([["click 20 20", "done"], ["done"]], patience: 1, frames: source)
        brain.submit("Send it")
        _ = await waitUntil { !self.sink.actions.isEmpty }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(ends.isEmpty)
        source.goOn()
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testNewWordsDuringAStallGetTheirOwnEnding() async {
        let source = Stalling()
        let brain = start([["click 20 20", "done"], ["click 100 60"], ["ask_user Which one?"]], patience: 1, frames: source)
        brain.submit("Send it")
        _ = await waitUntil { !self.sink.actions.isEmpty }
        try? await Task.sleep(for: .milliseconds(100))
        brain.submit("Use the other button")
        source.goOn()
        await ended(brain)
        XCTAssertEqual(ends.map(\.kind), [.asked], "the old check must not end the new words")
        XCTAssertTrue(server.text(1).contains("New words from the user: Use the other button"))
        XCTAssertEqual(sink.actions.count, 2)
    }

    func testASingleAppWhoseCaptureStaysStalledEnds() async {
        let app = AppSink()
        desktop.applicationPID = 42
        let brain = start([["click 20 20"], ["click 100 60"]], sink: app, frames: Stalling(applicationPID: 42))
        await run(brain, line: #line)
        XCTAssertLessThanOrEqual(server.count, 1)
        XCTAssertTrue([.failed, .stopped].contains(ends.last?.kind))
    }

    private final class AppSink: PreparedInputSink, @unchecked Sendable {
        let applicationPID: Int32? = 42
        func checkListening() throws {}
        func prepare(_ action: InputAction, destination: PointerDestination?) throws -> @Sendable () throws -> Void { {} }
        func perform(_ action: InputAction) throws {}
    }

    // MARK: Failed requests

    func testALostReplyGoesOnFromWhatItAlreadyDid() async {
        let frames = frames
        let (server, events) = (server, events)
        var options = LiveOptions()
        (options.settle, options.patience, options.recovers) = (10, 0.02, true)
        let brain = LiveBrain(options: options, key: "k", frames: frames, desktop: desktop, sink: sink, log: nil,
                              onEvent: { events.add($0) }, reader: { request, _, first, line in
            let call = server.add(request)
            first()
            if call == 1 {
                line("click 20 20")
                throw ProviderError.streamEnded
            }
            if call < 4 { throw ProviderError.server(status: 503) }
            if call == 4 { line("click 100 60"); return }
            frames.latest = Self.screen(9, 200)
            line("done")
        })
        brain.start()
        await run(brain)
        XCTAssertEqual(ends.map(\.kind), [.finished])
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 20, y: 20), count: 1), .click(CGPoint(x: 100, y: 60), count: 1)])
        XCTAssertTrue(server.text(1).contains("#1 click: sent"))
        XCTAssertTrue(server.text(1).contains("The connection was lost"))
        XCTAssertEqual(recoveries, 3)
    }

    func testAFailureOnlyTheUserCanFixEndsAtOnce() async {
        for error in [ProviderError.unauthorized, .quotaExceeded, .rateLimited(retryAfter: 600), .refused("no"), .invalidConfig("Reconnect")] {
            let (calls, before) = (server.count, ends.count)
            let brain = start([]) { _ in throw error }
            brain.submit("Send it")
            await ended(brain, before + 1)
            XCTAssertEqual(server.count, calls + 1, error.code)
            XCTAssertEqual(ends.last?.reason, .modelFailed)
            brain.shutdown()
        }
        XCTAssertEqual(recoveries, 0)
    }

    func testAnOutageThatLastsIsReported() async {
        await run(start([]) { _ in throw ProviderError.network })
        XCTAssertEqual(server.count, 1 + Recovery.mostRetries)
        XCTAssertEqual(ends.map(\.reason), [.modelFailed])
        XCTAssertEqual(ends.last?.note, ProviderError.network.hint)
    }

    func testStopEndsTheWaitForTheNextTry() async {
        let brain = start([], patience: 60) { _ in throw ProviderError.network }
        brain.submit("Send it")
        _ = await waitUntil { self.recoveries == 1 }
        brain.stopTask(.cancelled)
        let closed = await waitUntil(1) { !brain.isTaskOpen }
        XCTAssertTrue(closed)
        XCTAssertEqual(server.count, 1)
    }

    // MARK: The keyboard after a click in another app

    func testAClickThatOpenedAnotherAppDoesNotBlockItsKeyboard() async throws {
        let gate = LiveGate(), executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        func perform(_ line: String, turn: Int) async throws -> Rejection? {
            let context = StepContext(run: gate.ticket, turn: turn, frame: frames.latest!, windows: desktop.windows(),
                                      front: desktop.frontApp()?.pid, focus: desktop.focusedElement())
            guard case .refused(_, _, let reason, _) = await executor.perform(try Step(line: line), context) else { return nil }
            return reason
        }
        let whole = CGRect(x: 0, y: 0, width: 200, height: 120)
        desktop.targets = [known("Mail", pid: 5)]
        desktop.windowList = [WindowStamp(id: 5, pid: 5, bounds: whole, isOwn: false), WindowStamp(id: 1, pid: 42, bounds: whole, isOwn: false)]
        let clicked = try await perform("click 100 60", turn: 1)
        XCTAssertNil(clicked)
        // The click was for the Dock, which never has the keyboard. While nothing came forward, keys would go astray.
        executor.forgetClickElsewhere(front: 42)
        let early = try await perform("type hello", turn: 2)
        XCTAssertEqual(early, .focusChanged)
        desktop.front = (77, "com.example.mail")
        desktop.windowList = [WindowStamp(id: 9, pid: 77, bounds: whole, isOwn: false)]
        desktop.focused = known("", role: "AXTextField", pid: 77)
        executor.forgetClickElsewhere(front: 77)
        let typed = try await perform("type hello", turn: 3)
        XCTAssertNil(typed)
        XCTAssertEqual(sink.actions.last, .text("hello"))
    }

    func testTheKeyboardFollowsOnlyOnceThePictureShowsTheOtherApp() async {
        let whole = CGRect(x: 0, y: 0, width: 200, height: 120), desktop = desktop, stalled = Stalling()
        for source in [frames, stalled] as [any LiveFrameSource] {
            let (calls, sent, before) = (server.count, sink.actions.count, ends.count)
            desktop.front = (42, "com.example.editor")
            desktop.focused = known("", role: "AXTextField")
            desktop.targets = [known("Mail", pid: 5)]
            desktop.windowList = [WindowStamp(id: 5, pid: 5, bounds: whole, isOwn: false), WindowStamp(id: 1, pid: 42, bounds: whole, isOwn: false)]
            let brain = start(Array(repeating: [], count: calls) + [["click 100 60"], ["type hello"], ["type hello"], ["ask_user Done?"]], frames: source) { call in
                guard call == calls + 2 else { return }
                await MainActor.run {
                    desktop.front = (77, "com.example.mail")
                    desktop.windowList = [WindowStamp(id: 9, pid: 77, bounds: whole, isOwn: false)]
                    desktop.focused = known("", role: "AXTextField", pid: 77)
                }
            }
            brain.submit("Open Mail and write hello")
            await ended(brain, before + 1)
            let typed = sink.actions.dropFirst(sent).contains(.text("hello"))
            XCTAssertEqual(typed, source is FakeFrames, "with a stalled capture the model has never seen the other app")
            brain.shutdown()
        }
    }

    // MARK: Policy

    func testRetriesOnlyWhatPasses() {
        var recovery = Recovery()
        XCTAssertEqual(recovery.retry(after: .rateLimited(retryAfter: 20)), 20)
        XCTAssertNil(recovery.retry(after: .rateLimited(retryAfter: 31)))
        XCTAssertNil(recovery.retry(after: .invalidResponse("")), "only as the first failure in a row")
        XCTAssertNotNil(recovery.retry(after: .timeout))
        XCTAssertNil(recovery.retry(after: .timeout))
        recovery.answered()
        XCTAssertNotNil(recovery.retry(after: .invalidResponse("")))
        for _ in 0..<40 {
            recovery.answered()
            _ = recovery.retry(after: .network)
        }
        recovery.answered()
        XCTAssertNil(recovery.retry(after: .network), "one task cannot retry forever")
    }

    func testTheLogHoldsOnlyFixedWords() throws {
        for obstacle in [Recovery.Obstacle.stuck, .unverified("secret"), .offTrack, .repeating, .unchanged, .noCommand, .onlyLooking, .refused(.staleTarget)] {
            let clean = try XCTUnwrap(TraceSchema.clean(["event": "task_recovered", "reason": obstacle.reason, "recoveries": 2]))
            XCTAssertEqual(clean["reason"], .word(obstacle.reason))
            XCTAssertEqual(clean["recoveries"], .number(2))
            XCTAssertFalse(obstacle.note.contains("secret"))
            XCTAssertFalse(Recovery().message(for: obstacle, sent: true).contains("secret"))
        }
    }
}
