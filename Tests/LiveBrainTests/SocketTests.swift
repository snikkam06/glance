import CoreGraphics
import Providers
import XCTest
import SkySteerCore
@testable import LiveBrain

/// The lasting connection, against a made-up server in this process. Nothing here opens a socket or needs a key.
@MainActor final class SocketTests: XCTestCase {
    private var server: FakeServer!, folder = ""
    private let events = Collector(), sink = RecordingSink(), desktop = FakeDesktop(), https = Counter()
    private let frames = FakeFrames(makeFrame(id: 1, signature: calm))
    private static let calm = [UInt8](repeating: 100, count: 2560)
    private static let changed = [UInt8](repeating: 200, count: 40) + calm.dropFirst(40)

    override func setUp() async throws {
        TierMemory.reset()
        server = FakeServer()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("socket-\(UUID().uuidString)").path
    }

    override func tearDown() async throws {
        TierMemory.reset()
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func start(options: LiveOptions = LiveOptions(), key: String = "k", _ reply: @escaping FakeServer.Reply) throws -> LiveBrain {
        server.reply = reply
        let (server, events, https) = (server!, events, https)
        let brain = LiveBrain(options: options, key: key, frames: frames, desktop: desktop, sink: sink, log: try LiveRunLog(folder: folder),
                              onEvent: { events.add($0) }, reader: { _, _, first, line in
            _ = https.next()
            first()
            line("done")
        }, connect: { try server.connect() })
        brain.start()
        return brain
    }

    private func run(_ brain: LiveBrain, _ text: String, line: UInt = #line) async {
        let before = events.events.count
        brain.submit(text)
        let ok = await waitUntil(5) {
            self.events.events.dropFirst(before).contains { [.finished, .finishedWithoutAction, .failed, .stopped].contains($0.kind) } && !brain.isTaskOpen
        }
        XCTAssertTrue(ok, line: line)
    }

    private func logged(_ event: String) throws -> [TraceEvent] {
        TraceHistory.load(folder: folder).reversed().flatMap(\.events).filter { $0.name == event }
    }

    // MARK: Going on from the last reply

    func testMenuStepChecksFreshScreenWithoutChainingUnexecutedLines() async throws {
        var options = LiveOptions()
        options.liveMode = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            switch request.number {
            case 1: request.answer(["menu 40 20 click"])
            case 2: request.answer(["menu 80 50 hover", "click 110 80"])
            default: request.answer(["done"])
            }
        }
        defer { brain.shutdown() }
        await run(brain, "Show the submenu")
        XCTAssertEqual(https.count, 0)
        XCTAssertEqual(server.requests.count, 3)
        let second = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertEqual(second.body["previous_response_id"] as? String, "resp-1")
        XCTAssertTrue(second.text.contains("Menu step ended the reply"))
        XCTAssertGreaterThanOrEqual(second.pictures, 1)
        let last = try XCTUnwrap(server.requests.last)
        XCTAssertNil(last.body["previous_response_id"])
        XCTAssertFalse(last.text.contains("click 110 80"))
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 40, y: 20), count: 1), .move(CGPoint(x: 80, y: 50))])
    }

    func testAvatarCueInSubscriptionStreamNeedsNoExtraRequest() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            request.answer(["visi warm soft-nod", "done"])
        }
        defer { brain.shutdown() }
        await run(brain, "Check the screen")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(https.count, 0)
        let prompt = try XCTUnwrap(server.requests.first?.body["instructions"] as? String)
        XCTAssertTrue(prompt.contains("visi FEELING"))
        XCTAssertEqual(events.events.compactMap(\.cue).first?.gesture, .softNod)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testDisplayCueRestartsWithFullContext() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            request.answer(request.number == 1 ? ["visi calm tilt", "click 100 60"] : ["done"])
        }
        defer { brain.shutdown() }
        await run(brain, "Open the report")
        let next = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertNil(next.body["previous_response_id"])
        XCTAssertTrue(next.text.contains("#1 click: sent"))
        XCTAssertGreaterThanOrEqual(next.pictures, 1)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testCompletionDuringSettleRestartsWithFreshVerificationImage() async throws {
        var options = LiveOptions()
        options.liveMode = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("visi calm tilt\nclick 100 60\ndone\n")
            request.endText()
        }
        defer { brain.shutdown() }
        brain.submit("Open the report")
        let verifying = await waitUntil { (try? self.logged("checking_result").count) == 1 }
        guard verifying else { return XCTFail("No verification") }
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 200, count: 2560))
        server.requests[0].end()
        _ = await waitUntil { self.events.saidDone() }
        let next = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertNil(next.body["previous_response_id"])
        XCTAssertTrue(next.text.contains("#1 click: sent"))
        XCTAssertTrue(next.text.contains("Only look now"))
        XCTAssertTrue(next.text.contains("Instruction:"))
        XCTAssertGreaterThanOrEqual(next.pictures, 1)
        XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2])
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.opened, 1)
    }

    func testEarlyAnswerRestartsWithReadOnlyVerification() async throws {
        var options = LiveOptions()
        options.liveMode = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            request.answer(request.number == 1 ? ["click 100 60", "answer Complete"] : ["click 60 20"])
        }
        defer { brain.shutdown() }
        brain.submit("Read the result")
        _ = await waitUntil { !brain.isTaskOpen }
        let next = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertNil(next.body["previous_response_id"])
        XCTAssertTrue(next.text.contains("Your answer preceded the result"))
        XCTAssertGreaterThanOrEqual(next.pictures, 1)
        XCTAssertEqual(events.events.last?.kind, .finishedUnverified)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testCorrectionDiscardsACompletionStillDrainingDuringVerification() async throws {
        var options = LiveOptions()
        options.liveMode = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 100 60\ndone\n")
            request.endText()
        }
        defer { brain.shutdown() }
        brain.submit("Open the report")
        let verifying = await waitUntil { (try? self.logged("checking_result").count) == 1 }
        guard verifying else { return XCTFail("No verification") }
        brain.submit("Read the title instead")
        server.requests[0].end()
        _ = await waitUntil { !brain.isTaskOpen }
        let next = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertNil(next.body["previous_response_id"])
        XCTAssertTrue(next.text.contains("Read the title instead"))
        XCTAssertTrue(next.text.contains("#1 click: sent"))
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testDroppedLinesBreakTheChainEvenWithAValidCueOrCompletion() async throws {
        for tail in [["visi calm tilt"], ["done", "click 60 20"]] {
            var options = LiveOptions()
            options.liveMode = true
            server = FakeServer()
            let before = sink.actions.count
            let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
                request.answer(request.number == 1 ? ["visi calm tilt", "click 100 60"] + tail : ["done"])
            }
            defer { brain.shutdown() }
            await run(brain, "Open the report")
            let next = try XCTUnwrap(server.requests.dropFirst().first)
            XCTAssertNil(next.body["previous_response_id"])
            XCTAssertTrue(next.text.contains("Instruction: Open the report"))
            XCTAssertEqual(sink.actions.count, before + 1)
        }
    }

    func testPlanUsesOneUnnamedStreamAndReusesTheConnection() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            if !request.lane.isEmpty { return request.fail(400, "unsupported_parameter", param: "stream_id") }
            request.answer(request.number == 1 ? ["click 100 60"] : ["done"])
        }
        await run(brain, "Open the report")
        XCTAssertEqual(https.count, 0)
        XCTAssertEqual(server.opened, 1)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(server.requests.last?.body["previous_response_id"] as? String, "resp-1")
        XCTAssertTrue(server.requests.allSatisfy { $0.body["stream_id"] == nil })
    }

    func testIdenticalCaptureAfterWaitSkipsUploadOnlyWhenChained() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            switch request.number {
            case 1: request.answer(["wait 10"])
            case 2: request.fail(400, "previous_response_not_found")
            default: request.answer(["done"])
            }
        }
        await run(brain, "Wait for the spinner")
        XCTAssertEqual(server.requests.map(\.pictures), [1, 0, 1])
        XCTAssertNil(server.requests.last?.body["previous_response_id"])
        XCTAssertEqual(https.count, 0)
    }

    func testSimilarButNewCaptureIsUploadedAfterWait() async throws {
        let frames = frames, calm = Self.calm
        let brain = try start(key: PlanAccess.reference) { request, _ in
            if request.number == 1 {
                frames.latest = makeFrame(id: 2, signature: calm)
                request.answer(["wait 10"])
            } else { request.answer(["done"]) }
        }
        await run(brain, "Wait for the spinner")
        XCTAssertEqual(server.requests.map(\.pictures), [1, 1])
        XCTAssertNotNil(server.requests.last?.body["previous_response_id"])
    }

    func testLiveModePrewarmsAfterStopAndIgnoresAbandonedInput() async throws {
        var config = LiveOptions()
        config.liveMode = true
        let brain = try start(options: config, key: PlanAccess.reference) { request, _ in
            if request.number == 1 { request.begin() } else { request.answer(["done"]) }
        }
        defer { brain.shutdown() }
        brain.submit("Find the report")
        _ = await waitUntil { self.server.requests.count == 1 }
        let abandoned = try XCTUnwrap(server.requests.first)
        brain.stopTask()
        let ready = await waitUntil { !brain.isTaskOpen && self.server.opened == 2 && self.server.openNow == 1 }
        XCTAssertTrue(ready)
        XCTAssertEqual(server.requests.count, 1)
        abandoned.say("click 100 60\n")
        abandoned.end()
        await run(brain, "Read the title")
        XCTAssertEqual(server.opened, 2)
        XCTAssertEqual(https.count, 0)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertNil(server.requests.last?.body["previous_response_id"])
    }

    func testPlanRetiresAnUnfinishedSocketBeforeCorrection() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            if request.number == 1 { request.begin() } else { request.answer(["done"]) }
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.server.requests.count == 1 }
        await run(brain, "Actually just check the title")
        let abandoned = try XCTUnwrap(server.requests.first)
        abandoned.say("click 100 60\n")
        abandoned.end()
        XCTAssertEqual(server.opened, 2)
        XCTAssertEqual(https.count, 0)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertNil(server.requests.last?.body["previous_response_id"])
    }

    func testTheSecondTurnSendsOnlyWhatIsNew() async throws {
        let brain = try start { request, _ in request.answer(request.number == 1 ? ["click 100 60", "key cmd+s"] : ["done"]) }
        _ = await waitUntil { self.server.opened == 1 }
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(server.requests.count, 0, "an open connection sends nothing by itself")
        await run(brain, "Save the report")

        let (first, second) = (server.requests[0], server.requests[1])
        XCTAssertEqual(first.body["type"] as? String, "response.create")
        XCTAssertEqual(first.body["store"] as? Bool, false)
        XCTAssertEqual(first.body["model"] as? String, "gpt-6.1-terra")
        XCTAssertEqual(first.body["service_tier"] as? String, "fast")
        XCTAssertEqual((first.body["reasoning"] as? [String: String])?["effort"], "low")
        for key in ["stream", "background", "previous_response_id"] { XCTAssertNil(first.body[key], key) }
        XCTAssertTrue(first.text.contains("Instruction: Save the report"))

        XCTAssertEqual(second.body["previous_response_id"] as? String, "resp-1")
        XCTAssertEqual(second.lane, first.lane)
        XCTAssertEqual(second.text, "Results:\n#1 click: sent\n#2 key: sent")
        XCTAssertEqual(second.pictures, 1)
        XCTAssertNotNil(second.body["instructions"], "they do not carry over")
        XCTAssertEqual(server.opened, 1)

        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(server.requests.count, 2, "no picture leaves once the task is over")
        let sent = try logged("request_sent")
        XCTAssertEqual(sent.map { $0.word("transport") }, ["ws", "ws"])
        XCTAssertEqual(sent.map { $0.flag("reused") }, [false, true])
        XCTAssertEqual(sent.map { $0.flag("chained") }, [false, true])
        XCTAssertEqual(try logged("response_done").map { $0.word("tier") }, ["fast", "fast"])
        XCTAssertEqual((sent + (try logged("response_done"))).map { $0.word("effort") }, ["low", "low", "low", "low"])
        XCTAssertEqual(try logged("response_done").first?.number("cached_tokens"), 64)
        let text = try String(contentsOfFile: folder + "/" + FileManager.default.contentsOfDirectory(atPath: folder)[0], encoding: .utf8)
        for secret in ["resp-", "lane-", "Save the report"] { XCTAssertFalse(text.contains(secret), secret) }
        XCTAssertTrue(text.contains("socket_opened"))
    }

    func testLaunchCanStreamBeforePlanningOnTheNewScreen() async throws {
        var options = LiveOptions(config: ProviderConfig(model: OpenAIModel.terra.id, apiKey: PlanAccess.reference, effort: .noReasoning))
        options.liveMode = true
        options.adaptiveReasoning = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            switch request.number {
            case 1: request.begin(); request.say("open_app Notes\n")
            case 2: request.answer(["task_brief Compare the totals", "key return"])
            case 3: request.answer(["review_task"])
            default: request.answer(["done"])
            }
        }
        defer { brain.shutdown() }
        brain.submit("Open Notes and compare the totals across the documents")
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        XCTAssertEqual(server.requests.count, 1)
        let first = try XCTUnwrap(server.requests.first)
        XCTAssertTrue((first.body["instructions"] as? String)?.contains("open_app NAME on the first line") == true)
        desktop.front = (43, "com.apple.Notes")
        frames.latest = makeFrame(id: 2, signature: Self.changed)
        first.say("plan_task\nclick 100 60\n")
        first.endText()
        first.end()
        let finished = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(finished)
        XCTAssertEqual(desktop.opened, ["Notes"])
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.kinds().last, .finished)
        let requests = server.requests
        XCTAssertEqual(requests.map { ($0.body["reasoning"] as? [String: String])?["effort"] },
                       ["none", "high", "medium", "high"])
        XCTAssertTrue(requests.allSatisfy { $0.body["service_tier"] as? String == "priority" })
        XCTAssertEqual(try logged("request_sent").map { $0.word("phase") }, ["direct", "planning", "working", "reviewing"])
        let plan = try XCTUnwrap(requests.dropFirst().first)
        XCTAssertTrue((plan.body["instructions"] as? String)?.contains("Read-only planning") == true)
        XCTAssertNil(plan.body["previous_response_id"], "The trailing command was discarded")
        XCTAssertTrue(plan.text.contains("#1 open_app: sent"))
        let input = try XCTUnwrap(plan.body["input"] as? [[String: Any]])
        let parts = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
        XCTAssertTrue((parts.first?["text"] as? String)?.contains("com.apple.Notes") == true)
        XCTAssertEqual(events.events.filter { $0.kind == .request }.map(\.frameID), [1, 2, 2, 2])
    }

    func testCorrectionAfterStreamingLaunchCancelsPendingPlan() async throws {
        var options = LiveOptions()
        options.liveMode = true
        options.adaptiveReasoning = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            if request.number == 1 { request.begin(); request.say("open_app Notes\nplan_task\n") }
            else { request.answer(["done"]) }
        }
        defer { brain.shutdown() }
        brain.submit("Open Notes and compare the totals")
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        let old = try XCTUnwrap(server.requests.first)
        brain.submit("Actually, just leave it open")
        old.say("key return\n")
        old.endText()
        old.end()
        let finished = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(finished)
        XCTAssertEqual(desktop.opened, ["Notes"])
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(try logged("request_sent").map { $0.word("phase") }, ["direct", "direct"])
        let correction = try XCTUnwrap(server.requests.last)
        XCTAssertFalse((correction.body["instructions"] as? String)?.contains("open_app NAME on the first line") == true)
    }

    func testPlanCannotFollowAnotherKindOfAction() async throws {
        var options = LiveOptions()
        options.liveMode = true
        options.adaptiveReasoning = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            request.answer(["click 100 60", "plan_task", "key return"])
        }
        defer { brain.shutdown() }
        brain.submit("Compare the totals")
        let finished = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(events.kinds().last, .finishedUnverified)
    }

    func testAdaptivePlanKeepsDirectActionsFastAndBriefAcrossChainReset() async throws {
        var options = LiveOptions(config: ProviderConfig(model: OpenAIModel.terra.id, apiKey: PlanAccess.reference, effort: .noReasoning))
        options.adaptiveReasoning = true
        options.liveMode = true
        let brain = try start(options: options, key: PlanAccess.reference) { request, _ in
            switch request.number {
            case 1: request.answer(["click 100 60"])
            case 2: request.answer(["done"])
            case 3: request.answer(["plan_task"])
            case 4: request.answer(["task_brief Check totals"])
            case 5: request.fail(400, "previous_response_not_found")
            case 6: request.answer(["review_task"])
            default: request.answer(["done"])
            }
        }
        await run(brain, "Open the report")
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(sink.actions.count, 1)
        await run(brain, "Compare the totals")
        let requests = server.requests
        XCTAssertEqual(requests.map { ($0.body["reasoning"] as? [String: String])?["effort"] },
                       ["none", "none", "none", "high", "medium", "medium", "high"])
        XCTAssertTrue(requests.allSatisfy { $0.body["service_tier"] as? String == "priority" })
        let sent = try logged("request_sent")
        XCTAssertTrue(sent.allSatisfy { $0.word("sent_tier") == "priority" })
        XCTAssertEqual(sent.suffix(4).map { $0.word("phase") }, ["planning", "working", "working", "reviewing"])
        guard requests.count == 7 else { return }
        XCTAssertNotNil(requests[4].body["previous_response_id"])
        XCTAssertNil(requests[5].body["previous_response_id"])
        for request in requests.suffix(3) {
            let input = try XCTUnwrap(request.body["input"] as? [[String: Any]])
            let parts = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
            XCTAssertTrue((parts.first?["text"] as? String)?.contains("Check totals") == true)
            XCTAssertFalse((request.body["instructions"] as? String)?.contains("Check totals") == true)
        }
        XCTAssertEqual(https.count, 0)
        for file in try FileManager.default.contentsOfDirectory(atPath: folder) {
            let trace = try String(contentsOfFile: folder + "/" + file, encoding: .utf8)
            XCTAssertFalse(trace.contains("Check totals"))
        }
    }

    func testQuickExecuteChangesOnlyTheEffortAndKeepsTheChain() async throws {
        let options = LiveOptions(config: ProviderConfig(model: "gpt-6.1-terra", effort: .noReasoning))
        let brain = try start(options: options) { request, _ in request.answer(request.number == 1 ? ["click 100 60"] : ["done"]) }
        await run(brain, "Open the report")
        XCTAssertEqual(server.requests.map { ($0.body["reasoning"] as? [String: String])?["effort"] }, ["none", "none"])
        XCTAssertEqual(server.requests.map { $0.body["service_tier"] as? String }, ["fast", "fast"])
        XCTAssertEqual(server.requests.map(\.pictures), [1, 1])
        XCTAssertEqual(server.requests.last?.body["previous_response_id"] as? String, "resp-1")
        XCTAssertEqual(try logged("request_sent").map { $0.word("effort") }, ["none", "none"])
    }

    func testANewTaskCarriesTextButNoChainAndNoOldPicture() async throws {
        let brain = try start { request, _ in request.answer(request.number == 1 ? ["click 100 60"] : ["done"]) }
        await run(brain, "Open the report")
        await run(brain, "Close it")
        let third = server.requests[2]
        XCTAssertNil(third.body["previous_response_id"])
        XCTAssertTrue(third.text.contains("Instruction: Open the report") && third.text.contains("Instruction: Close it"))
        XCTAssertEqual(third.pictures, 1)
        XCTAssertEqual(server.opened, 1)
    }

    func testARefusedStepGoesOnFromTheReplyAndSaysWhatDidNotRun() async throws {
        let brain = try start { request, _ in request.answer(request.number == 1 ? ["click 500 60", "click 20 20"] : ["done"]) }
        await run(brain, "Open the report")
        let second = server.requests[1]
        XCTAssertEqual(second.body["previous_response_id"] as? String, "resp-1", "the pictures the model has seen stay on the server")
        XCTAssertTrue(second.text.contains("#1 click: not done"), second.text)
        XCTAssertTrue(second.text.contains("The lines after that one did not run."), "the model must not believe in the second click")
        XCTAssertFalse(second.text.contains("Instruction: Open the report"), "only what is new")
        XCTAssertEqual(sink.actions, [], "neither click ran")
        XCTAssertEqual(server.opened, 1)
    }

    func testPicturesDoNotPileUpOnTheServer() async throws {
        let brain = try start { request, _ in request.answer(request.number < 15 ? ["click 100 60"] : ["done"]) }
        await run(brain, "Click it many times")
        var held = 0, most = 0
        for request in server.requests {
            held = request.body["previous_response_id"] == nil ? 1 : held + 1
            most = max(most, held)
            XCTAssertEqual(request.pictures, 1)
        }
        XCTAssertEqual(most, LiveSocket.maxPictures)
        XCTAssertEqual(server.requests.count, 15)
    }

    /// Notes on screens of two apps in turn: requests that start over show earlier screens, chained ones never do.
    func testEveryContextHoldsAtMostSixPicturesAndAChainSendsNoEarlierOne() async throws {
        let step = Counter()
        desktop.onFocus = { [desktop, frames] in
            let next = step.next()
            desktop.front = (42, next % 3 == 0 ? "com.example.browser" : "com.example.editor")
            frames.latest = makeFrame(id: next + 1, signature: [UInt8](repeating: UInt8(30 + next * 50 % 200), count: 2560))
        }
        let brain = try start { request, _ in request.answer(request.number < 16 ? ["note page \(request.number)"] : ["done"]) }
        await run(brain, "Copy the list into the site")
        var held = 0, rebuiltWithEarlier = 0
        for request in server.requests {
            let chained = request.body["previous_response_id"] != nil
            held = chained ? held + request.pictures : request.pictures
            XCTAssertLessThanOrEqual(held, LiveSocket.maxPictures, "request \(request.number)")
            if chained {
                XCTAssertEqual(request.pictures, 1, "request \(request.number)")
                XCTAssertFalse(String(describing: request.body["input"]).contains("Earlier screen"))
            } else if request.pictures > 1 { rebuiltWithEarlier += 1 }
        }
        XCTAssertGreaterThan(rebuiltWithEarlier, 0, "a request that starts over shows what the other app showed")
    }

    func testAChainThatWouldPassSixPicturesStartsOverWithTheWholeContext() async throws {
        server.reply = { request, _ in request.answer(["done"]) }
        let socket = socket()
        let earlier = (1...3).map { EarlierScreen(makeFrame(id: $0), app: "com.example.editor") }
        let detail = FrameDetail(jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), region: CGRect(x: 0, y: 0, width: 20, height: 20),
                                 pixels: CGSize(width: 40, height: 40))
        func send(_ chain: LiveSocket.Chain?, detail: FrameDetail? = nil) async throws -> LiveSocket.Chain? {
            var request = LiveRequest(options: LiveOptions(), history: [["role": "user", "content": "Instruction: x"]],
                                      frame: makeFrame(id: 9), chain: chain)
            (request.detail, request.earlier) = (detail, earlier)
            return try await socket.respond(request, log: nil, onFirst: {}, onLine: { _ in })
        }
        // Started over: the current picture, the part, three earlier screens.
        let first = try await send(nil, detail: detail)
        XCTAssertEqual(server.requests[0].pictures, 5)
        XCTAssertEqual(first?.pictures, 5)
        // One more fits, and the earlier screens are not sent again.
        let second = try await send(first)
        XCTAssertEqual(server.requests[1].body["previous_response_id"] as? String, "resp-1")
        XCTAssertEqual(server.requests[1].pictures, 1)
        XCTAssertNil(second, "six held: the next one starts over")
        // A part on top of five would make seven, so it starts over before sending.
        _ = try await send(first, detail: detail)
        XCTAssertNil(server.requests[2].body["previous_response_id"])
        XCTAssertEqual(server.requests[2].pictures, 5)
        XCTAssertTrue(server.requests[2].text.contains("Instruction: x"))
        // A single screen on its own chain adds one each time.
        let single = try await send(LiveSocket.Chain(responseID: "resp-3", lane: server.requests[2].lane, link: 1, pictures: 1, lines: 1))
        XCTAssertEqual(server.requests[3].pictures, 1)
        XCTAssertEqual(single?.pictures, 2)
    }

    func testOpeningTheTaskFieldRetainsTheSelectionForATypedCorrection() async throws {
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 100 60\n")
        }
        defer { brain.shutdown() }
        brain.submit("Make this shape orange")
        _ = await waitUntil { self.sink.actions.count == 1 }
        brain.stopTask(.typing)
        _ = await waitUntil { brain.canContinue }
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 60, count: 2560))
        await run(brain, "Actually make it blue")
        let correction = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(correction.pictures, 2)
        XCTAssertTrue(correction.text.contains("Make this shape orange"))
        XCTAssertTrue(correction.text.contains("New words from the user: Actually make it blue"))
        XCTAssertEqual(sink.actions.count, 1)
        await run(brain, "What time is it?")
        XCTAssertEqual(server.requests.last?.pictures, 1, "The next task has no pictures from the edit")
    }

    func testCorrectionKeepsVisualReferenceButReplansOnTheCurrentScreen() async throws {
        frames.latest = makeFrame(id: 1, signature: [UInt8](repeating: 40, count: 2560))
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 100 60\n")
        }
        defer { brain.shutdown() }
        brain.submit("Make this shape orange")
        _ = await waitUntil { self.sink.actions.count == 1 }
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 90, count: 2560))
        brain.submit("Actually make it blue")
        _ = await waitUntil { self.events.saidDone() }
        let request = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(request.pictures, 2)
        XCTAssertNil(request.body["previous_response_id"])
        XCTAssertTrue(request.text.contains("Make this shape orange"))
        XCTAssertTrue(request.text.contains("Actually make it blue"))
        XCTAssertEqual(sink.actions.count, 1)
    }

    /// Speech that began on another thread voids the turn, even when the rest of its reply arrives before the brain hears of it.
    func testSpeechThatBeganDuringTheEndOfARefusedReplyLeavesNoChain() async throws {
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 500 60\nclick 20 20\n")
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.events.events.contains { $0.kind == .rejected } }
        let ticket = brain.gate.advance(held: true)
        server.requests[0].endText()
        server.requests[0].end()
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(server.requests.count, 1, "nothing goes out while the user speaks")
        brain.holdForSpeech(ticket: ticket)
        brain.hear(text: "Use the other one", ticket: brain.gate.advance())
        _ = await waitUntil { self.events.saidDone() }
        let second = server.requests[1]
        XCTAssertNil(second.body["previous_response_id"])
        XCTAssertTrue(second.text.contains("Instruction: Open the report") && second.text.contains("Use the other one"))
        XCTAssertEqual(sink.actions, [], "the line after the refused one never ran")
    }

    // MARK: The last line, which has no newline

    func testItWaitsForTheEndOfTheReplyAndRunsOnce() async throws {
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 100 60")
            request.endText()
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.server.requests.count == 1 }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(sink.actions.isEmpty)
        server.requests[0].end()
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
        XCTAssertEqual(server.requests[1].body["previous_response_id"] as? String, "resp-1")
    }

    func testALineOfAMessageThatWasCutOffNeverRuns() async throws {
        let brain = try start { request, _ in
            request.begin()
            request.say("click 10")
            request.say("0 6")
            request.endText("incomplete")
            request.fail(500, "server_error")
        }
        await run(brain, "Open the report")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.events.last?.kind, .failed)
    }

    func testALineNobodyCalledCompleteIsNotRunWhenTheConnectionDrops() async throws {
        let brain = try start { request, server in
            request.begin()
            request.say("click 100 60")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { server.drop() }
        }
        await run(brain, "Open the report")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(events.events.last?.kind, .failed)
        XCTAssertEqual(server.requests.count, 1)
    }

    /// Every way a reply can end or go on elsewhere in the middle of a line. None of them may run that line.
    func testHalfALineIsNeverCompletedByAnotherMessage() async throws {
        let cases: [(String, @Sendable (FakeServer.Request) -> Void)] = [
            ("another message", { $0.say("click 10", item: "a"); $0.add("b"); $0.say("0 60\n", item: "b") }),
            ("another part", { $0.say("click 10", item: "a"); $0.say("0 60\n", item: "a", part: 1) }),
            ("cut off, then another", { $0.say("click 10", item: "a"); $0.endText("incomplete", item: "a"); $0.say("0 60\n", item: "b") }),
            ("cut off, then a normal end", { $0.say("click 100 60", item: "a"); $0.endText("incomplete", item: "a"); $0.end() }),
            ("the end of some other message", { $0.say("click 100 60", item: "a"); $0.endText(item: "b"); $0.fail(500, "server_error") }),
            ("no status", { $0.say("click 100 60", item: "a"); $0.endText(nil, item: "a"); $0.fail(500, "server_error") }),
        ]
        for (name, reply) in cases {
            server = FakeServer()
            let brain = try start { request, _ in request.begin(); reply(request) }
            await run(brain, "Open the report")
            XCTAssertTrue(sink.actions.isEmpty, name)
            XCTAssertEqual(events.events.last?.kind, .failed, name)
            XCTAssertEqual(server.requests.count, 1, name)
            brain.shutdown()
        }
    }

    /// A finished first message does not mean the reply is over: new words and a stop still void what follows.
    func testAfterTheFirstOfTwoMessagesNewWordsOrAStopStillCancel() async throws {
        for stops in [false, true] {
            server = FakeServer()
            let already = sink.actions.count
            frames.latest = makeFrame(id: 1, signature: Self.calm)
            let brain = try start { request, _ in
                guard request.number == 1 else { return request.answer(["done"]) }
                request.begin()
                request.say("click 100 60", item: "a")
                request.endText(item: "a")
                request.say("click 4", item: "b")
            }
            brain.submit("Open the report")
            _ = await waitUntil { self.sink.actions.count == already + 1 }
            if stops { brain.stopTask() } else {
                brain.submit("No, the other one")
                _ = await waitUntil { self.server.requests.count == 2 }
                XCTAssertEqual(server.requests.count, 2)
                XCTAssertNil(server.requests.last?.body["previous_response_id"])
            }
            server.requests[0].say("0 20\n", item: "b")
            server.requests[0].endText(item: "b")
            server.requests[0].end()
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(sink.actions.count, already + 1, "stops: \(stops)")
            brain.shutdown()
        }
    }

    func testTwoWholeMessagesRunInOrder() async throws {
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            for (item, line) in [("a", "click 100 60"), ("b", "click 40 20")] {
                request.add(item)
                request.say(line, item: item)
                request.endText(item: item)
            }
            request.end()
        }
        await run(brain, "Open both")
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .click(CGPoint(x: 40, y: 20), count: 1)])
        XCTAssertEqual(server.requests[1].body["previous_response_id"] as? String, "resp-1")
    }

    // MARK: Corrections, takeover, a changed screen

    func testACorrectionWhileTheScreenSettlesDropsTheCompletedReplyChain() async throws {
        var options = LiveOptions()
        options.settle = 300
        let brain = try start(options: options) { request, _ in
            request.answer(request.number == 1 ? ["click 100 60"] : ["done"])
        }
        brain.submit("Open the report")
        let clicked = await waitUntil { self.events.events.contains { $0.kind == .posted } }
        guard clicked else { return XCTFail("no click") }
        frames.latest = makeFrame(id: 2, signature: [UInt8](repeating: 200, count: 2560))
        await run(brain, "Use the other report")
        let second = try XCTUnwrap(server.requests.dropFirst().first)
        XCTAssertNil(second.body["previous_response_id"])
        XCTAssertEqual(second.pictures, 2, "One reference to the original view and one current screen")
        let input = try XCTUnwrap(second.body["input"] as? [[String: Any]])
        let labels = input.compactMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
        XCTAssertEqual(labels.count, 2)
        XCTAssertTrue(labels.first?.contains("it is not the current screen") == true)
        XCTAssertTrue(labels.last?.hasPrefix("Current screen") == true)
        XCTAssertTrue(second.text.contains("Use the other report"))
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testACorrectionAbandonsTheOldReplyAndItsLateLines() async throws {
        let brain = try start { request, _ in
            guard request.number == 1 else { return request.answer([request.number == 2 ? "click 40 20" : "done"]) }
            request.begin()
            request.say("click 100 60\n")
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.sink.actions.count == 1 }
        brain.submit("No, the other one")
        _ = await waitUntil { self.server.requests.count == 2 }
        server.requests[0].say("click 100 60\nclick 100 60\n")
        server.requests[0].end()
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .click(CGPoint(x: 40, y: 20), count: 1)])
        let second = server.requests[1]
        XCTAssertNil(second.body["previous_response_id"])
        XCTAssertNotEqual(second.lane, server.requests[0].lane, "the old reply would hold up its own lane")
        XCTAssertTrue(second.text.contains("click: sent") && second.text.contains("No, the other one"))
        XCTAssertEqual(server.opened, 1)
    }

    func testTakeoverEndsItAndNothingLateRuns() async throws {
        let brain = try start { request, _ in
            request.begin()
            request.say("click 100 60\n")
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.sink.actions.count == 1 }
        let ticket = brain.gate.advance(stop: true)
        server.requests[0].say("click 100 60\n")
        brain.stopTask(.takeoverClick, advance: false, ticket: ticket)
        server.requests[0].say("click 100 60\n")
        server.requests[0].end()
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertFalse(brain.isTaskOpen)
    }

    func testAChangedScreenLeavesTheReplyAlone() async throws {
        let brain = try start { request, _ in
            if request.number == 1 { request.begin() } else { request.answer(["done"]) }
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.server.requests.count == 1 }
        frames.latest = makeFrame(id: 2, signature: Self.changed)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(server.requests.count, 1)
        server.requests[0].say("click 100 60")
        server.requests[0].end()
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(server.requests[1].body["previous_response_id"] as? String, "resp-1")
        XCTAssertEqual(try logged("stream_cancelled").count, 0)
    }

    func testASlowUploadDoesNotHoldUpACorrectionOrTheMainThread() async throws {
        server.uploadMs = 600
        let brain = try start { request, _ in request.answer(["done"]) }
        brain.submit("Open the report")
        _ = await waitUntil { self.events.kinds().contains(.request) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let corrected = nowMs()
        brain.submit("No, the other one")
        _ = await waitUntil { self.events.kinds().filter { $0 == .request }.count == 2 }
        XCTAssertLessThan(nowMs() - corrected, 200)
        _ = await waitUntil { self.events.saidDone() }
        XCTAssertFalse(server.sentOnMainThread)
    }

    // MARK: Trouble

    func testRepeatedMissingContextStopsTryingContinuationsButKeepsSocket() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            if request.body["previous_response_id"] != nil { return request.fail(400, "previous_response_not_found") }
            request.answer(request.number < 6 ? ["click 100 60"] : ["done"])
        }
        await run(brain, "Advance through the slides")
        XCTAssertEqual(server.requests.filter { $0.body["previous_response_id"] != nil }.count, 2)
        XCTAssertEqual(server.opened, 1)
        XCTAssertEqual(sink.actions.count, 3)
        XCTAssertEqual(https.count, 0)
    }

    func testAForgottenReplyIsReplacedByTheWholeContextOnce() async throws {
        let brain = try start { request, _ in
            switch request.number {
            case 1: request.answer(["click 100 60"])
            case 2: request.fail(400, "previous_response_not_found")
            default: request.answer(["done"])
            }
        }
        await run(brain, "Open the report")
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertNil(server.requests[2].body["previous_response_id"])
        XCTAssertTrue(server.requests[2].text.contains("Instruction: Open the report") && server.requests[2].text.contains("click: sent"))
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(server.opened, 1)
        XCTAssertEqual(try logged("request_retried").map { $0.word("reason") }, ["chain_missing"])
    }

    func testAConnectionLostBeforeAnyOutputIsReplacedOnce() async throws {
        let brain = try start { request, server in
            if request.number == 2 { server.drop() } else { request.answer(request.number == 1 ? ["click 100 60"] : ["done"]) }
        }
        await run(brain, "Open the report")
        XCTAssertEqual(server.opened, 2)
        XCTAssertNil(server.requests[2].body["previous_response_id"], "the new connection knows nothing")
        XCTAssertTrue(server.requests[2].text.contains("click: sent"))
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(https.count, 0)
    }

    func testAConnectionLostAfterAnActionIsNeverSentAgain() async throws {
        let brain = try start { request, server in
            guard request.number == 1 else { return request.answer(["done"]) }
            request.begin()
            request.say("click 100 60\n")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { server.drop() }
        }
        await run(brain, "Open the report")
        XCTAssertEqual(events.events.last?.kind, .failed)
        XCTAssertEqual(events.events.last?.note, ProviderError.streamEnded.hint)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(https.count, 0)
        await run(brain, "Go on")
        XCTAssertTrue(server.requests[1].text.contains("click: sent"))
        XCTAssertNil(server.requests[1].body["previous_response_id"])
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testAFailedHandshakeUsesHTTPSAndSaysSo() async throws {
        server.refuses = true
        let brain = try start { request, _ in request.answer(["done"]) }
        await run(brain, "Open the report")
        XCTAssertEqual(https.count, 1)
        XCTAssertEqual(events.events.last?.kind, .finishedWithoutAction)
        XCTAssertEqual(try logged("transport_fallback").map { $0.word("reason") }, ["handshake"])
        // The next task gives the socket another chance.
        server.refuses = false
        await run(brain, "Close it")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(https.count, 1)
    }

    func testErrorsKeepTheirMeaning() async throws {
        let cases: [(Int, String, String)] = [(401, "invalid_api_key", "unauthorized"), (429, "rate_limit_exceeded", "rate_limited"),
                                              (429, "insufficient_quota", "quota_exceeded"), (503, "server_error", "server_error")]
        for (status, code, failure) in cases {
            server = FakeServer()
            let brain = try start { request, _ in request.fail(status, code) }
            await run(brain, "Open the report")
            XCTAssertEqual(server.requests.count, 1, code)
            XCTAssertEqual(events.events.last?.kind, .failed)
            XCTAssertFalse(events.events.last?.note?.contains("SECRET") == true)
            XCTAssertEqual(TraceHistory.load(folder: folder).first?.failure, failure)
            brain.shutdown()
            try FileManager.default.removeItem(atPath: folder)
        }
        XCTAssertEqual(https.count, 0)
    }

    func testARefusedTierIsLeftOutFromThenOn() async throws {
        let brain = try start { request, _ in
            if request.body["service_tier"] != nil { request.fail(400, "unsupported_value", param: "service_tier") } else { request.answer(["done"]) }
        }
        await run(brain, "Open the report")
        await run(brain, "Close it")
        XCTAssertEqual(server.requests.map { $0.body["service_tier"] != nil }, [true, false, false])
        XCTAssertEqual(try logged("request_sent").map { $0.word("sent_tier") }, ["fast", "omitted", "omitted"])
        XCTAssertEqual(https.count, 0)
    }

    func testEndingTheSessionClosesTheConnectionAtOnce() async throws {
        let brain = try start { request, _ in
            request.begin()
            request.say("click 100 60\n")
        }
        brain.submit("Open the report")
        _ = await waitUntil { self.sink.actions.count == 1 }
        brain.shutdown()
        XCTAssertEqual(server.openNow, 0)
        server.requests[0].say("click 100 60\n")
        brain.submit("Again")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(server.opened, 1, "a closed session never connects again")
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertEqual(https.count, 0)
    }

    private func closed() throws -> [[String: Any]] {
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder).first)
        return try String(contentsOfFile: folder + "/" + name, encoding: .utf8).split(separator: "\n")
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["event"] as? String == "socket_closed" }
    }

    /// What opening the task field and turning on hands-free do.
    func testGettingReadyForATaskConnectsOnlyWhenTheConnectionIsGone() async throws {
        let brain = try start { request, _ in request.answer(["done"]) }
        _ = await waitUntil { self.server.opened == 1 }
        brain.openConnection()
        brain.openConnection()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(server.opened, 1)

        server.drop()
        _ = await waitUntil { (try? self.closed().count) == 1 }
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(server.openNow, 0, "it does not come back by itself")
        brain.openConnection()
        brain.openConnection()
        let isBack = await waitUntil { self.server.openNow == 1 }
        XCTAssertTrue(isBack, "it connects again before Send")
        XCTAssertEqual(server.requests.count, 0, "only a handshake")
        XCTAssertFalse(brain.isTaskOpen)
        await run(brain, "Open the report")
        XCTAssertEqual(server.opened, 2)
        XCTAssertEqual(https.count, 0)
        brain.shutdown()
        brain.openConnection()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(server.opened, 2, "nor after the session")
    }

    func testAClosedConnectionIsLoggedOnceWithoutContent() async throws {
        let brain = try start { request, _ in request.answer(["done"]) }
        await run(brain, "Open the secret report")
        try? await Task.sleep(nanoseconds: 80_000_000)
        server.drop()
        _ = await waitUntil { (try? self.closed().count) == 1 }
        brain.openConnection()
        _ = await waitUntil { self.server.openNow == 1 }
        brain.shutdown()
        let lines = try closed()
        XCTAssertEqual(lines.map { $0["reason"] as? String }, ["connection_lost", "session_ended"])
        XCTAssertEqual(lines.map { $0["requests"] as? Int }, [1, 0])
        for line in lines {
            XCTAssertEqual(Set(line.keys), ["event", "t_ms", "brain", "reason", "alive_ms", "idle_ms", "requests"])
        }
        let alive = try XCTUnwrap(lines[0]["alive_ms"] as? Double), idle = try XCTUnwrap(lines[0]["idle_ms"] as? Double)
        XCTAssertGreaterThanOrEqual(idle, 80)
        XCTAssertGreaterThan(alive, idle)
    }

    // MARK: The connection alone

    private func request(_ options: LiveOptions = LiveOptions()) -> LiveRequest {
        LiveRequest(options: options, history: [["role": "user", "content": "Instruction: x"]], frame: makeFrame(id: 1), chain: nil)
    }

    private func socket(_ change: (inout LiveSocket.Timeouts) -> Void = { _ in }) -> LiveSocket {
        var timeouts = LiveSocket.Timeouts()
        change(&timeouts)
        let server = server!
        return LiveSocket(timeouts: timeouts) { try server.connect() }
    }

    func testSilenceEndsInHTTPSBeforeOutputAndInAFailureAfterIt() async {
        server.reply = { _, _ in }
        do {
            _ = try await socket { $0.firstEvent = 60 }.respond(request(), log: nil, onFirst: {}, onLine: { _ in })
            XCTFail("Expected no answer")
        } catch { XCTAssertEqual((error as? LiveSocket.Unavailable)?.reason, "no_answer") }
        server.reply = { request, _ in request.begin(); request.say("click 1 1\n") }
        do {
            _ = try await socket { ($0.firstEvent, $0.gap) = (60, 60) }.respond(request(), log: nil, onFirst: {}, onLine: { _ in })
            XCTFail("Expected a timeout")
        } catch { XCTAssertEqual(error as? ProviderError, .timeout) }
    }

    func testSilentSubscriptionRecoversOnTheNextConnection() async throws {
        let server = server!
        server.reply = { request, _ in
            if request.number == 2 { request.answer(["done"]) }
        }
        let socket = LiveSocket(timeouts: .init(firstEvent: 120), singleStream: true) { try server.connect() }
        defer { socket.close() }
        do {
            _ = try await socket.respond(request(), log: nil, onFirst: {}, onLine: { _ in XCTFail("unexpected output") })
            XCTFail("Expected fallback")
        } catch { XCTAssertEqual((error as? LiveSocket.Unavailable)?.reason, "no_answer") }
        let next = try await socket.respond(request(), log: nil, onFirst: {}, onLine: { _ in })
        XCTAssertNotNil(next)
        XCTAssertEqual(server.opened, 2)
    }

    func testPlanPreviewCannotBlockOrInjectIntoTheFinalRequest() async throws {
        let brain = try start(key: PlanAccess.reference) { request, _ in
            if request.number == 1 { request.begin() } else { request.answer(["done"]) }
        }
        defer { brain.shutdown() }
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        let revision = try XCTUnwrap(brain.gate.reviseSpeech(ticket))
        brain.previewSpeech("Find the title in this document", ticket: ticket, revision: revision)
        _ = await waitUntil { self.server.requests.count == 1 }
        let preview = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(server.openNow, 2)
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice("Find the title in this document", ticket: next, original: ticket, enabled: true)
        _ = await waitUntil { !brain.isTaskOpen }
        preview.say("key return\n")
        preview.end()
        XCTAssertTrue(events.saidDone())
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(server.opened, 2)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(https.count, 0)
    }

    func testAHandshakeThatHangsIsGivenUpAndHurriedTheNextTime() async {
        server.hangs = true
        let socket = socket { $0.handshake = 400 }
        for limit in [400.0, 300.0] {
            let start = nowMs()
            do { _ = try await socket.respond(request(), log: nil, onFirst: {}, onLine: { _ in }); XCTFail("Expected no connection") } catch {
                XCTAssertEqual((error as? LiveSocket.Unavailable)?.reason, "handshake")
            }
            XCTAssertGreaterThanOrEqual(nowMs() - start, limit)
            XCTAssertLessThan(nowMs() - start, limit + 90)
        }
    }

    func testLanesOfAbandonedRepliesComeBackWhenTheyEnd() async {
        server.reply = { request, _ in request.begin() }
        let socket = socket()
        for round in 1...50 {
            let task = Task { try await socket.respond(self.request(), log: nil, onFirst: {}, onLine: { _ in XCTFail("late line") }) }
            _ = await waitUntil { self.server.requests.count == round }
            task.cancel()
            _ = await task.result
            server.requests[round - 1].say("click 1 1\n")
            server.requests[round - 1].end()
        }
        XCTAssertEqual(server.opened, 1)
        XCTAssertLessThanOrEqual(Set(server.requests.map(\.lane)).count, 3)
    }

    func testRepliesThatNeverEndCostANewConnectionNotAStall() async {
        server.reply = { request, _ in request.begin() }
        let socket = socket()
        for round in 1...33 {
            let task = Task { try await socket.respond(self.request(), log: nil, onFirst: {}, onLine: { _ in }) }
            _ = await waitUntil { self.server.requests.count == round }
            task.cancel()
            _ = await task.result
        }
        XCTAssertEqual(server.requests.count, 33)
        XCTAssertEqual(server.opened, 2)
    }

    func testAnOldConnectionIsReplacedBetweenTasks() async {
        let socket = socket { $0.idle = 50 }
        socket.open()
        _ = await waitUntil { self.server.opened == 1 }
        try? await Task.sleep(nanoseconds: 80_000_000)
        socket.open()
        _ = await waitUntil { self.server.opened == 2 }
        XCTAssertEqual(server.openNow, 1)
        socket.close()
        XCTAssertEqual(server.openNow, 0)
    }
}

// MARK: A server in memory

final class FakeServer: @unchecked Sendable {
    typealias Reply = @Sendable (Request, FakeServer) -> Void

    struct Request: @unchecked Sendable {
        let number: Int, body: [String: Any]
        fileprivate let channel: Channel
        var lane: String { body["stream_id"] as? String ?? "" }
        private var input: [[String: Any]] { body["input"] as? [[String: Any]] ?? [] }
        var text: String { input.compactMap { $0["content"] as? String }.joined(separator: "\n") }
        var pictures: Int {
            input.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "input_image" }.count
        }

        private func push(_ event: [String: Any]) {
            channel.push(lane.isEmpty ? event : event.merging(["stream_id": lane]) { $1 })
        }
        func begin() { push(["type": "response.created", "response": ["id": "resp-\(number)"]]) }
        func say(_ text: String, item: String = "msg", part: Int = 0) {
            push(["type": "response.output_text.delta", "delta": text, "item_id": item, "content_index": part])
        }
        func add(_ item: String) { push(["type": "response.output_item.added", "item": ["type": "message", "id": item]]) }
        func endText(_ status: String? = "completed", item: String = "msg") {
            var fields = ["type": "message", "id": item]
            fields["status"] = status
            push(["type": "response.output_item.done", "item": fields])
        }
        func end() {
            push(["type": "response.completed", "response": [
                "id": "resp-\(number)", "service_tier": "fast", "reasoning": ["effort": "low"],
                "usage": ["input_tokens": 100, "output_tokens": 5, "input_tokens_details": ["cached_tokens": 64]]] as [String: Any]])
        }
        func answer(_ lines: [String]) {
            begin()
            say(lines.joined(separator: "\n"))
            endText()
            end()
        }
        func fail(_ status: Int, _ code: String, param: String = "") {
            push(["type": "error", "status": status, "error": ["code": code, "message": "SECRET", "param": param]])
        }
    }

    final class Channel: ResponsesChannel, @unchecked Sendable {
        private let server: FakeServer
        private let stream: AsyncThrowingStream<String, Error>, input: AsyncThrowingStream<String, Error>.Continuation
        fileprivate init(server: FakeServer) {
            self.server = server
            (stream, input) = AsyncThrowingStream<String, Error>.makeStream()
        }
        func opened() async throws {
            if server.refuses { throw ProviderError.network }
            while server.hangs, !server.isClosed(self) { try await Task.sleep(nanoseconds: 5_000_000) }
            if server.hangs { throw ProviderError.cancelled }
            server.didOpen(self)
        }
        func send(_ text: String) async throws {
            if server.uploadMs > 0 { try await Task.sleep(nanoseconds: server.uploadMs * 1_000_000) }
            server.receive(text, on: self)
        }
        func receive() async throws -> String {
            for try await text in stream { return text }
            throw URLError(.networkConnectionLost)
        }
        func push(_ event: [String: Any]) {
            input.yield(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func close() {
            input.finish(throwing: URLError(.networkConnectionLost))
            server.didClose(self)
        }
    }

    private let lock = NSLock()
    private var list: [Request] = [], count = 0, live: [ObjectIdentifier: Channel] = [:], onMain = false
    /// Kept alive, as a new channel at the address of a freed one would pass for closed.
    private var gone: [ObjectIdentifier: Channel] = [:]
    var reply: Reply = { _, _ in }
    var refuses = false, hangs = false, uploadMs: UInt64 = 0
    var requests: [Request] { lock.withLock { list } }
    var opened: Int { lock.withLock { count } }
    var openNow: Int { lock.withLock { live.count } }
    var sentOnMainThread: Bool { lock.withLock { onMain } }

    func connect() throws -> any ResponsesChannel { Channel(server: self) }
    func drop() { lock.withLock { Array(live.values) }.forEach { $0.close() } }

    fileprivate func isClosed(_ channel: Channel) -> Bool { lock.withLock { gone[ObjectIdentifier(channel)] != nil } }
    fileprivate func didOpen(_ channel: Channel) { lock.withLock { count += 1; live[ObjectIdentifier(channel)] = channel } }
    fileprivate func didClose(_ channel: Channel) {
        lock.withLock {
            live[ObjectIdentifier(channel)] = nil
            gone[ObjectIdentifier(channel)] = channel
        }
    }
    fileprivate func receive(_ text: String, on channel: Channel) {
        let isMain = pthread_main_np() != 0
        let request = lock.withLock { () -> Request in
            onMain = onMain || isMain
            let request = Request(number: list.count + 1, body: try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any], channel: channel)
            list.append(request)
            return request
        }
        reply(request, self)
    }
}
