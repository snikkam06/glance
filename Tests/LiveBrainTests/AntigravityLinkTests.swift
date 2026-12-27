import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

/// The lasting connection to Gemini, against a made-up ACP server in this process.
@MainActor final class AntigravityLinkTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = [], first = 0
        func add(_ line: String) { lock.withLock { items.append(line) } }
        func began() { lock.withLock { first += 1 } }
        var all: [String] { lock.withLock { items } }
        var firsts: Int { lock.withLock { first } }
    }
    private let agent = FakeAgent(), lines = Lines()
    private var links: [AntigravityLink] = []

    override func tearDown() async throws { links.forEach { $0.close() } }

    private func link(_ timeouts: AntigravityLink.Timeouts = .init(), log: LiveRunLog? = nil, reply: @escaping FakeAgent.Reply) -> AntigravityLink {
        agent.reply = reply
        let link = AntigravityLink(model: "gemini-helium", thinking: "low", continues: true, timeouts: timeouts, log: log) { [agent] in try agent.connect() }
        links.append(link)
        return link
    }

    private func request(_ words: [String], chain: LiveSocket.Chain? = nil, notes: String? = nil) -> LiveRequest {
        var options = LiveOptions(config: ProviderConfig(provider: .antigravity, model: "gemini-helium", coordinates: .thousandths, geminiThinking: "low"))
        options.liveMode = true
        var request = LiveRequest(options: options, history: words.map { ["role": "user", "content": $0] }, frame: makeFrame(id: 1), chain: chain)
        request.notes = notes
        return request
    }

    private func send(_ link: AntigravityLink, _ request: LiveRequest) -> Task<LiveSocket.Chain?, Error> {
        let lines = lines
        return Task.detached { try await link.respond(request, steering: nil, log: nil, onFirst: lines.began, onLine: lines.add) }
    }

    private func failure(_ task: Task<LiveSocket.Chain?, Error>, line: UInt = #line) async -> Error? {
        do { _ = try await task.value } catch { return error }
        XCTFail("no error", line: line)
        return nil
    }

    // MARK: Streaming

    func testEachWholeLineArrivesWhileTheReplyIsStillComing() async throws {
        let link = link { prompt, _ in
            prompt.think()
            prompt.say("click 1")
        }
        let task = send(link, request(["Go"]))
        let began = await waitUntil { self.lines.firsts == 1 }
        XCTAssertTrue(began, "the first output is reported when it comes, not when the reply is complete")
        XCTAssertEqual(lines.all, [], "half a command is no command")
        agent.prompts[0].say("0 20\nkey ret")
        let ran = await waitUntil { self.lines.all == ["click 10 20"] }
        XCTAssertTrue(ran)
        agent.prompts[0].say("urn")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(lines.all, ["click 10 20"])
        agent.prompts[0].end()
        let chain = try await task.value
        XCTAssertEqual(lines.all, ["click 10 20", "key return"])
        XCTAssertEqual(chain?.lines, 2)
        XCTAssertEqual(lines.firsts, 1)
    }

    func testAReplyThatDoesNotEndNormallyNeverHandsOverItsLastPiece() async {
        for reason in ["max_tokens", "max_turn_requests", "refusal", "cancelled", "something_new"] {
            let link = link { prompt, _ in
                prompt.say("click 10 20\nkey cmd+")
                prompt.end(reason)
            }
            let error = await failure(send(link, request(["Go"]))) as? ProviderError
            XCTAssertNotNil(error, reason)
            if reason == "refusal", case .refused = error {} else if reason == "refusal" { XCTFail("\(String(describing: error))") }
        }
        XCTAssertEqual(lines.all, Array(repeating: "click 10 20", count: 5))
    }

    func testAnotherMessageNeverCompletesHalfALine() async {
        let link = link { prompt, _ in
            prompt.say("key cmd+", message: "a")
            prompt.say("q\n", message: "b")
            prompt.end()
        }
        _ = await failure(send(link, request(["Go"])))
        XCTAssertEqual(lines.all, [])
    }

    func testToolsAndPermissionsEndTheTurn() async {
        for asks in [false, true] {
            let link = link { prompt, _ in
                if asks { prompt.askPermission() } else { prompt.callTool() }
                prompt.answer(["click 10 20"])
            }
            _ = await failure(send(link, request(["Go"])))
        }
        XCTAssertEqual(lines.all, [])
        XCTAssertEqual(agent.refusals, [-32601])
    }

    // MARK: One process, one conversation

    func testAFollowUpReusesProcessSessionAndSettings() async throws {
        let link = link { prompt, _ in prompt.answer(["wait 10"]) }
        link.open()
        let ready = await waitUntil { link.isReady }
        XCTAssertTrue(ready)
        XCTAssertEqual(agent.prompts.count, 0, "warming up sends no prompt")
        var chain = try await send(link, request(["First"], notes: "NOTES")).value
        chain?.from = 1
        let next = try await send(link, request(["First", "Results"], chain: chain, notes: "NOTES")).value
        XCTAssertNotNil(next)
        XCTAssertEqual(agent.launches.count, 1)
        XCTAssertEqual(agent.sent("initialize").count, 1)
        let (first, second) = (agent.prompts[0], agent.prompts[1])
        XCTAssertEqual(first.session, second.session)
        XCTAssertEqual(agent.sessions("session/set_config_option").filter { $0 == first.session }.count, 2)
        XCTAssertTrue(first.text.contains("First") && first.text.contains("NOTES"))
        XCTAssertTrue(second.text.contains("Results"))
        XCTAssertFalse(second.text.contains("First") || second.text.contains("NOTES"), "the server already has these")
        XCTAssertEqual([first.pictures, second.pictures], [1, 1])
        XCTAssertFalse(first.text.contains("pixels") || first.text.contains("You operate a Mac"))
        let stats = link.stats
        XCTAssertEqual([stats.launches, stats.recoveries, stats.requests, stats.reused, stats.continued], [1, 0, 2, 1, 1])
        XCTAssertNotNil(stats.processMs)
        XCTAssertNotNil(stats.sessionMs)
        XCTAssertEqual(stats.outputTokens, 5)
    }

    func testAnUnchainedRequestStartsAFreshConversation() async throws {
        let link = link { prompt, _ in prompt.answer(["wait 10"]) }
        _ = try await send(link, request(["Old task"])).value
        _ = try await send(link, request(["New task"])).value
        let (first, second) = (agent.prompts[0], agent.prompts[1])
        XCTAssertNotEqual(first.session, second.session)
        XCTAssertFalse(second.text.contains("Old task"))
        let closed = await waitUntil { self.agent.sessions("session/close").contains(first.session) }
        XCTAssertTrue(closed)
        XCTAssertEqual(agent.launches.count, 1)
    }

    func testAFullConversationStartsOver() async throws {
        let link = link { prompt, _ in prompt.answer(["wait 10"]) }
        var chain = try await send(link, request(["First"])).value, sessions = 1
        for _ in 2...LiveSocket.maxPictures + 1 {
            chain?.from = 1
            chain = try await send(link, request(["First", "Results"], chain: chain)).value
        }
        sessions = Set(agent.prompts.map(\.session)).count
        XCTAssertEqual(sessions, 2)
        XCTAssertTrue(agent.prompts.last!.text.contains("First"), "the new conversation has everything")
    }

    func testUnconfirmedSettingsNeverSendAPrompt() async {
        agent.ignoresSettings = true
        let link = link { prompt, _ in prompt.answer(["click 10 20"]) }
        _ = await failure(send(link, request(["Go"])))
        XCTAssertEqual(agent.prompts.count, 0)
        XCTAssertEqual(lines.all, [])
    }

    // MARK: Interruptions

    func testNothingOfACancelledReplyReachesTheNextRequest() async throws {
        let link = link { prompt, _ in if prompt.number == 1 { prompt.say("click 1 1\nclick 2") } }
        let first = send(link, request(["Blue"]))
        _ = await waitUntil { self.lines.all.count == 1 }
        first.cancel()
        let error = await failure(first)
        XCTAssertTrue(error is CancellationError)
        let second = send(link, request(["Red"]))
        _ = await waitUntil { self.agent.prompts.count == 2 }
        let (old, new) = (agent.prompts[0], agent.prompts[1])
        XCTAssertNotEqual(old.session, new.session)
        old.say(" 2\nclick 3 3\n")
        old.end()
        new.say("click 9 9")
        new.end()
        _ = try await second.value
        XCTAssertEqual(lines.all, ["click 1 1", "click 9 9"])
        XCTAssertEqual(agent.sessions("session/cancel"), [old.session])
        XCTAssertEqual(agent.launches.count, 1, "an interruption costs no new process")
    }

    func testTextOfAnEarlierTurnInTheSameConversationIsRefused() async throws {
        let link = link { prompt, _ in
            prompt.say(prompt.number == 1 ? "wait 10" : "click 1 1\n", message: "same")
            prompt.end()
        }
        var chain = try await send(link, request(["First"])).value
        chain?.from = 1
        _ = await failure(send(link, request(["First", "Next"], chain: chain)))
        XCTAssertEqual(lines.all, ["wait 10"])
    }

    // MARK: Recovery

    func testALostProcessIsReplacedAndAnUnansweredRequestSentAgainOnce() async throws {
        let link = link { prompt, agent in
            if prompt.number == 1 { agent.drop() } else { prompt.answer(["wait 10"]) }
        }
        _ = try await send(link, request(["Go"])).value
        XCTAssertEqual(lines.all, ["wait 10"])
        XCTAssertEqual(agent.launches.count, 2)
        XCTAssertEqual(link.stats.recoveries, 1)
        XCTAssertTrue(agent.prompts[1].text.contains("Go"))
    }

    func testARequestWithOutputIsNeverSentAgain() async throws {
        let link = link { prompt, agent in
            prompt.say("click 10 20\nclick")
        }
        let task = send(link, request(["Go"]))
        _ = await waitUntil { self.lines.all.count == 1 }
        agent.drop()
        let error = await failure(task) as? ProviderError
        XCTAssertEqual(error, .streamEnded)
        XCTAssertEqual(agent.prompts.count, 1)
        let back = await waitUntil { link.isReady }
        XCTAssertTrue(back, "the next request finds a connection")
    }

    func testAMissingConversationStartsOverWithTheWholeContext() async throws {
        let link = link { prompt, _ in
            if prompt.number == 2 { prompt.fail(-32002) } else { prompt.answer(["wait 10"]) }
        }
        var chain = try await send(link, request(["First"])).value
        chain?.from = 1
        _ = try await send(link, request(["First", "Next"], chain: chain)).value
        XCTAssertEqual(agent.prompts.count, 3)
        XCTAssertTrue(agent.prompts[2].text.contains("First") && agent.prompts[2].text.contains("Next"))
    }

    func testAnExpiredSignInSaysSoAndSendsNothing() async {
        agent.refusal = -32000
        let link = link { prompt, _ in prompt.answer(["click 10 20"]) }
        let error = await failure(send(link, request(["Go"]))) as? ProviderError
        guard case .invalidConfig(let text) = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertTrue(text.contains("agy acp --login"))
        XCTAssertEqual(agent.prompts.count, 0)
        XCTAssertEqual(agent.running, 0)
    }

    func testASignInThatExpiresLaterIsReadAgainByANewProcess() async throws {
        let link = link { prompt, _ in if prompt.number == 1 { prompt.fail(-32000) } else { prompt.answer(["wait 10"]) } }
        let error = await failure(send(link, request(["Go"]))) as? ProviderError
        guard case .invalidConfig = error else { return XCTFail("\(String(describing: error))") }
        _ = try await send(link, request(["Go"])).value
        XCTAssertEqual(agent.launches.count, 2)
        XCTAssertEqual(agent.prompts[1].launch, 2)
    }

    func testAHangingProcessIsGivenUp() async {
        let short = AntigravityLink.Timeouts(setup: 60, firstOutput: 60, gap: 60)
        agent.silent = ["initialize"]
        let deaf = link(short) { _, _ in }
        _ = await failure(send(deaf, request(["Go"])))
        XCTAssertEqual(agent.running, 0)
        agent.silent = []
        let mute = link(short) { _, _ in }
        let error = await failure(send(mute, request(["Go"]))) as? ProviderError
        XCTAssertEqual(error, .timeout)
    }

    func testClosingEndsTheProcessForGood() async {
        let link = link { _, _ in }
        let task = send(link, request(["Go"]))
        _ = await waitUntil { self.agent.prompts.count == 1 }
        link.close()
        let error = await failure(task)
        XCTAssertTrue(error is CancellationError)
        link.open()
        XCTAssertEqual(agent.running, 0)
        XCTAssertEqual(agent.launches.count, 1)
    }

    // MARK: Traces

    func testTheLogHoldsNumbersAndNamesOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder)
        let link = link(log: log) { prompt, _ in
            prompt.think()
            prompt.answer(["type SECRET"])
        }
        _ = try await link.respond(request(["SECRET"]), steering: nil, log: log, onFirst: {}, onLine: { _ in })
        link.close()
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("SECRET") || text.contains("/tmp") || text.contains("other\""), text)
        for part in ["\"transport\":\"acp\"", "\"host\":\"antigravity\"", "process_ms", "initialize_ms", "session_ms", "encode_ms",
                     "dispatch_ms", "first_output", "first_thought", "thought_tokens", "tokens_per_s", "session_ended"] {
            XCTAssertTrue(text.contains(part), part)
        }
    }
}

/// Whole tasks with Gemini as the model: the same loop, checks and Live Mode as with ChatGPT.
@MainActor final class AntigravityTaskTests: XCTestCase {
    private let agent = FakeAgent(), previews = FakeAgent(), events = Collector(), sink = RecordingSink(), desktop = FakeDesktop()
    private let metrics = LivePerformance()
    private let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 100, count: Signature.columns * Signature.rows)))
    private var brain: LiveBrain!

    override func tearDown() async throws { brain?.shutdown() }

    private func start(live: Bool = true, previews: Bool = false, _ reply: @escaping FakeAgent.Reply) {
        agent.reply = reply
        var options = LiveOptions(config: ProviderConfig(provider: .antigravity, model: "gemini-helium", coordinates: .thousandths, geminiThinking: "low"))
        (options.liveMode, options.previews) = (live, previews)
        let (agent, speculation, events) = (agent, self.previews, events)
        brain = LiveBrain(options: options, key: "", frames: frames, desktop: desktop, sink: sink, log: nil, onEvent: { events.add($0) },
                          reader: { _, _, _, _ in XCTFail("no one-off request") }, performance: metrics, agent: { instructions in
            try (instructions.contains("The user is still speaking") ? speculation : agent).connect(instructions)
        })
        brain.start()
    }

    private func finished(line: UInt = #line) async {
        let ended = await waitUntil(5) { !self.brain.isTaskOpen && !self.events.events.isEmpty }
        XCTAssertTrue(ended, line: line)
    }

    func testCommandsRunBeforeTheReplyEndsAndTheNextRequestCarriesTheTask() async throws {
        start { prompt, _ in
            if prompt.number == 1 { prompt.say("click 500 500\nclick 250 250\nkey ") } else { prompt.answer(["done"]) }
        }
        brain.submit("Click both")
        let ran = await waitUntil { self.sink.actions.count == 2 }
        XCTAssertTrue(ran, "two commands of an unfinished reply")
        // 0 to 1000 over a 200 x 120 picture.
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .click(CGPoint(x: 50, y: 30), count: 1)])
        agent.prompts[0].say("tab")
        agent.prompts[0].end()
        await finished()
        XCTAssertTrue(events.saidDone())
        XCTAssertEqual(sink.actions.count, 3)
        // A conversation of its own, which knows the task, the commands that ran and nothing of the server's making.
        XCTAssertEqual(Set(agent.prompts.map(\.session)).count, 2)
        XCTAssertTrue(agent.prompts[1].text.contains("Click both") && agent.prompts[1].text.contains("You replied earlier:\nclick 500 500"))
        XCTAssertTrue(agent.prompts[1].text.contains("Results:"))
        XCTAssertEqual(agent.launches.count, 1)
        XCTAssertNotNil(metrics.firstCommand)
        XCTAssertNotNil(metrics.betweenActions)
        XCTAssertEqual(metrics.connectionStats?.launches, 1)
    }

    func testANewTaskStartsInAFreshConversationOnTheSameProcess() async throws {
        start { prompt, _ in prompt.answer(["done"]) }
        brain.submit("First task")
        await finished()
        let before = agent.prompts.count
        brain.submit("Second task")
        let asked = await waitUntil { self.agent.prompts.count > before }
        XCTAssertTrue(asked)
        await finished()
        XCTAssertNotEqual(agent.prompts[0].session, agent.prompts[before].session)
        XCTAssertEqual(agent.launches.count, 1)
    }

    func testACorrectionVoidsTheOldReply() async throws {
        start { prompt, _ in if prompt.number == 1 { prompt.say("click 500 500\n") } }
        brain.submit("Make it blue")
        _ = await waitUntil { self.sink.actions.count == 1 }
        brain.submit("Actually make it red")
        _ = await waitUntil { self.agent.prompts.count == 2 }
        let (old, new) = (agent.prompts[0], agent.prompts[1])
        old.say("click 1 1\nclick 2 2\n")
        old.end()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertNotEqual(old.session, new.session)
        XCTAssertTrue(new.text.contains("Make it blue") && new.text.contains("Actually make it red") && new.text.contains("#1 click: sent"),
                      "the task goes on with what was asked and done")
        agent.reply = { prompt, _ in prompt.answer(["done"]) }
        new.answer(["click 250 250"])
        await finished()
        XCTAssertEqual(sink.actions.count, 2)
    }

    func testStopVoidsWhatStillArrives() async throws {
        start { _, _ in }
        brain.submit("Click it")
        _ = await waitUntil { self.agent.prompts.count == 1 }
        brain.stopTask()
        agent.prompts[0].answer(["click 500 500"])
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions, [])
        let cancelled = await waitUntil { self.agent.sessions("session/cancel").count == 1 }
        XCTAssertTrue(cancelled)
    }

    func testShutdownEndsBothProcesses() async {
        start(previews: true) { _, _ in }
        let up = await waitUntil { self.agent.running == 1 && self.previews.running == 1 }
        XCTAssertTrue(up, "the preview process is ready before the first words")
        brain.shutdown()
        XCTAssertEqual([agent.running, previews.running], [0, 0])
    }

    func testAnswersAndDrawingsUseTheSameScale() throws {
        let size = CGSize(width: 200, height: 120)
        func parse(_ line: String) throws -> LiveCommand { try Step(line: line, coordinates: .thousandths, imageSize: size).command }
        XCTAssertEqual(try parse("answer 500 500 Here"), .answer("Here", at: CGPoint(x: 100, y: 60)))
        XCTAssertEqual(try parse("answer 2024 1500 people came"), .answer("2024 1500 people came", at: nil))
    }

    func testThePromptNamesOneUnit() {
        var options = LiveOptions(config: ProviderConfig(provider: .antigravity, model: "g", coordinates: .thousandths))
        for (pixels, _) in LivePrompt.units { XCTAssertTrue(LivePrompt.liveInstructions.contains(pixels), "\(pixels) was reworded") }
        for live in [false, true] {
            options.liveMode = live
            let prompt = LivePrompt.agent(options, preview: false)
            XCTAssertTrue(prompt.contains("0 to 1000"))
            XCTAssertTrue(prompt.hasPrefix("Answer fast"))
            XCTAssertEqual(prompt.contains("click_label Details"), live)
            XCTAssertFalse(prompt.replacingOccurrences(of: "Lines, not pixels", with: "").lowercased().contains("pixel"), prompt)
        }
        let preview = LivePrompt.agent(options, preview: true)
        XCTAssertTrue(preview.contains("no commands or coordinates"))
        XCTAssertFalse(preview.contains("click_label") || preview.contains("open_app"))
    }

    func testADetailIsDescribedInTheSameScale() throws {
        let options = LiveOptions(config: ProviderConfig(provider: .antigravity, model: "g", coordinates: .thousandths))
        var request = LiveRequest(options: options, history: [], frame: makeFrame(id: 1), chain: nil)
        request.detail = FrameDetail(jpeg: Data([1]), region: CGRect(x: 50, y: 30, width: 100, height: 60), pixels: CGSize(width: 100, height: 60))
        let blocks = request.blocks(chain: nil)
        XCTAssertTrue(blocks.contains { ($0["text"] as? String)?.contains("The part 250 250 500 500") == true })
        XCTAssertEqual(blocks.filter { $0["type"] as? String == "image" }.count, 2)
    }

    // MARK: Act while speaking

    func testAnExplicitLaunchNeedsNoModel() async {
        start { _, _ in }
        brain.submit("Open Notes")
        await finished()
        XCTAssertEqual(desktop.opened, ["Notes"])
        XCTAssertEqual(agent.prompts.count, 0)
    }

    func testAPreviewHasItsOwnProcessAndCannotActOrHoldUpTheTask() async throws {
        previews.reply = { prompt, _ in prompt.answer(["click 500 500", "The title is at the top"]) }
        start(previews: true) { prompt, _ in prompt.answer(["done"]) }
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        let words = "Find the title in this document"
        brain.previewSpeech(words, ticket: ticket, revision: try XCTUnwrap(brain.gate.reviseSpeech(ticket)))
        let asked = await waitUntil { self.previews.prompts.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(agent.prompts.count, 0)
        XCTAssertTrue(previews.launches[0].contains("no commands or coordinates"))
        XCTAssertTrue(previews.prompts[0].text.contains("Unfinished speech: find the title in this document"))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions, [], "a preview only describes")
        // The next preview never answers, and the task does not care.
        previews.reply = { _, _ in }
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice(words, ticket: next, original: ticket, enabled: true)
        await finished()
        XCTAssertEqual(agent.prompts.count, 1)
        XCTAssertEqual(sink.actions, [])
    }

    func testARewrittenPhraseDropsItsPreview() async throws {
        start(previews: true) { prompt, _ in prompt.answer(["done"]) }
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        brain.previewSpeech("Find the title in this document", ticket: ticket, revision: try XCTUnwrap(brain.gate.reviseSpeech(ticket)))
        _ = await waitUntil { self.previews.prompts.count == 1 }
        brain.previewSpeech("Count the rows of that other table", ticket: ticket, revision: try XCTUnwrap(brain.gate.reviseSpeech(ticket)))
        let replaced = await waitUntil { self.previews.prompts.count == 2 }
        XCTAssertTrue(replaced)
        previews.prompts[0].answer(["STALE"])
        previews.prompts[1].answer(["FRESH"])
        try await Task.sleep(nanoseconds: 60_000_000)
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice("Count the rows of that other table", ticket: next, original: ticket, enabled: true)
        await finished()
        XCTAssertFalse(agent.prompts[0].text.contains("STALE"))
        XCTAssertTrue(agent.prompts[0].text.contains("FRESH"))
    }
}
