import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

/// The connection to Claude, against a made-up Claude Code in this process.
@MainActor final class ClaudeLinkTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = [], first = 0
        func add(_ line: String) { lock.withLock { items.append(line) } }
        func began() { lock.withLock { first += 1 } }
        var all: [String] { lock.withLock { items } }
        var firsts: Int { lock.withLock { first } }
    }
    private let claude = FakeClaude(), lines = Lines()
    private var links: [ClaudeLink] = []

    override func tearDown() async throws { links.forEach { $0.close() } }

    private func link(_ timeouts: ClaudeLink.Timeouts = .init(), spare: Bool = true, log: LiveRunLog? = nil,
                      reply: @escaping FakeClaude.Reply = { prompt, _ in prompt.answer(["wait 10"]) }) -> ClaudeLink {
        claude.reply = reply
        let link = ClaudeLink(keepsSpare: spare, timeouts: timeouts, log: log) { [claude] in try claude.connect() }
        links.append(link)
        return link
    }

    private func request(_ words: [String], chain: LiveSocket.Chain? = nil, notes: String? = nil) -> LiveRequest {
        var options = LiveOptions(config: ProviderConfig(provider: .claude, model: "sonnet", thinking: "low"))
        options.liveMode = true
        var request = LiveRequest(options: options, history: words.map { ["role": "user", "content": $0] }, frame: makeFrame(id: 1), chain: chain)
        request.notes = notes
        return request
    }

    private func send(_ link: ClaudeLink, _ request: LiveRequest) -> Task<LiveSocket.Chain?, Error> {
        let lines = lines
        return Task.detached { try await link.respond(request, steering: nil, log: nil, onFirst: lines.began, onLine: lines.add) }
    }

    private func failure(_ task: Task<LiveSocket.Chain?, Error>, line: UInt = #line) async -> Error? {
        do { _ = try await task.value } catch { return error }
        XCTFail("no error", line: line)
        return nil
    }

    // MARK: The account

    func testOnlyAClaudePlanEverGetsAMessage() async {
        let accounts: [(FakeClaude.Object, ProviderError)] = [
            (["tokenSource": "none", "apiProvider": "firstParty"], ClaudeCode.signedOut),
            (["tokenSource": "claude.ai", "apiKeySource": "ANTHROPIC_API_KEY", "apiProvider": "firstParty"], ClaudeCode.billed),
            (["subscriptionType": "Claude Pro", "apiKeySource": "apiKeyHelper"], ClaudeCode.billed),
            (["subscriptionType": "Claude Pro", "apiProvider": "bedrock"], ClaudeCode.billed),
        ]
        for (account, expected) in accounts {
            claude.account = account
            let error = await failure(send(link(), request(["Go"]))) as? ProviderError
            XCTAssertEqual(error, expected)
        }
        XCTAssertEqual(claude.prompts.count, 0)
        XCTAssertEqual(claude.running, [])
    }

    func testAKeyOrToolsThatTurnUpLaterEndTheTurn() async {
        claude.keySource = "ANTHROPIC_API_KEY"
        let error = await failure(send(link { prompt, _ in prompt.answer(["click 10 20"]) }, request(["Go"]))) as? ProviderError
        XCTAssertEqual(error, ClaudeCode.billed)
        (claude.keySource, claude.tools) = ("none", ["Bash"])
        _ = await failure(send(link { prompt, _ in prompt.answer(["click 10 20"]) }, request(["Go"])))
        XCTAssertEqual(lines.all, [])
    }

    func testTheCatalogSendsNoPromptAndLeavesNoProcess() async throws {
        let claude = claude
        let catalog = try await ClaudeCatalog.load { try claude.connect() }
        XCTAssertEqual(catalog.models.map(\.id), ["opus", "sonnet", "plain"])
        XCTAssertEqual(catalog.models.map(\.name), ["Opus 5.5", "Sonnet 5.5", "Plain"])
        XCTAssertEqual(catalog.models.map(\.efforts), [["low", "high"], ["low", "medium"], []])
        XCTAssertEqual(claude.prompts.count, 0)
        XCTAssertEqual(claude.running, [])
    }

    // MARK: Streaming

    func testEachWholeLineArrivesWhileTheReplyIsStillComing() async throws {
        let link = link { prompt, _ in
            prompt.begin()
            prompt.think()
            prompt.say("click 1")
        }
        let task = send(link, request(["Go"]))
        let began = await waitUntil { self.lines.firsts == 1 }
        XCTAssertTrue(began)
        XCTAssertEqual(lines.all, [], "half a command is no command")
        claude.prompts[0].say("0 20\nkey ret")
        let ran = await waitUntil { self.lines.all == ["click 10 20"] }
        XCTAssertTrue(ran)
        claude.prompts[0].say("urn")
        claude.prompts[0].end()
        let chain = try await task.value
        XCTAssertEqual(lines.all, ["click 10 20", "key return"], "whole messages only repeat what was streamed")
        XCTAssertEqual(chain?.lines, 2)
        let stats = link.stats
        XCTAssertEqual([stats.inputTokens, stats.cachedTokens, stats.thoughtTokens, stats.outputTokens], [100, 64, 2, 5])
    }

    func testTheTextOfAnErrorIsNeverACommand() async {
        let expected: [(Int?, ProviderError)] = [(401, ClaudeCode.signedOut), (429, .rateLimited(retryAfter: nil)), (529, .server(status: 529)),
                                                 (400, .badRequest(status: 400)), (nil, ClaudeCode.failure)]
        for (status, wanted) in expected {
            let error = await failure(send(link { prompt, _ in prompt.fail(status) }, request(["Go"]))) as? ProviderError
            XCTAssertEqual(error, wanted)
        }
        XCTAssertEqual(lines.all, [])
    }

    func testAnEndedPlanAllowanceIsNamed() async {
        let link = link { prompt, _ in
            prompt.channel.push(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected"]])
            prompt.fail(429)
        }
        let error = await failure(send(link, request(["Go"]))) as? ProviderError
        XCTAssertEqual(error, .quotaExceeded)
    }

    func testAReplyThatDoesNotEndNormallyNeverHandsOverItsLastPiece() async {
        for reason in ["max_tokens", "refusal", "tool_use", "something_new"] {
            _ = await failure(send(link { prompt, _ in
                prompt.begin()
                prompt.say("click 10 20\nkey cmd+")
                prompt.end(reason)
            }, request(["Go"])))
        }
        XCTAssertEqual(lines.all, Array(repeating: "click 10 20", count: 4))
    }

    func testAReplyTheCLIBeginsAgainNeverRunsTwice() async {
        let link = link { prompt, _ in
            prompt.begin("a")
            prompt.say("click 10 20\n")
            prompt.answer(["click 10 20", "key return"])
        }
        let error = await failure(send(link, request(["Go"]))) as? ProviderError
        XCTAssertEqual(error, .streamEnded)
        XCTAssertEqual(lines.all, ["click 10 20"])
        XCTAssertEqual(claude.prompts.count, 1)
    }

    func testToolsPermissionsAndBrokenMessagesEndTheTurn() async {
        for kind in 0..<3 {
            _ = await failure(send(link { prompt, _ in
                prompt.begin()
                switch kind {
                case 0: prompt.callTool()
                case 1: prompt.askPermission()
                default:
                    prompt.say("click 1")
                    prompt.channel.push("{\"type\":\"stream_ev")
                }
                prompt.say("0 20\n")
                prompt.end()
            }, request(["Go"])))
        }
        XCTAssertEqual(lines.all, [])
    }

    func testARetryIsWaitedForButNotForMinutes() async throws {
        _ = try await send(link { prompt, _ in
            prompt.retry(529)
            prompt.answer(["wait 10"])
        }, request(["Go"])).value
        XCTAssertEqual(lines.all, ["wait 10"])
        let busy = await failure(send(link { prompt, _ in prompt.retry(529, attempt: 4) }, request(["Go"]))) as? ProviderError
        XCTAssertEqual(busy, .server(status: 529))
        let expired = await failure(send(link { prompt, _ in prompt.retry(401) }, request(["Go"]))) as? ProviderError
        XCTAssertEqual(expired, ClaudeCode.signedOut, "trying again does not sign in")
    }

    // MARK: One process, one conversation

    func testAFollowUpGoesOnWithOnlyWhatIsNew() async throws {
        let link = link()
        link.open()
        let ready = await waitUntil { link.isReady }
        XCTAssertTrue(ready)
        XCTAssertEqual(claude.prompts.count, 0, "warming up sends no prompt")
        var chain = try await send(link, request(["First"], notes: "NOTES")).value
        chain?.from = 1
        let next = try await send(link, request(["First", "Results"], chain: chain, notes: "NOTES")).value
        XCTAssertNotNil(next)
        let (first, second) = (claude.prompts[0], claude.prompts[1])
        XCTAssertEqual(first.launch, second.launch)
        XCTAssertTrue(first.text.contains("First") && first.text.contains("NOTES"))
        XCTAssertTrue(first.text.contains("pixels"), "the size of the picture is told")
        XCTAssertTrue(second.text.contains("Results"))
        XCTAssertFalse(second.text.contains("First") || second.text.contains("NOTES"), "the conversation already has these")
        XCTAssertEqual([first.pictures, second.pictures], [1, 1])
        let source = first.blocks.compactMap { $0["source"] as? [String: Any] }.first
        XCTAssertEqual(source?["media_type"] as? String, "image/jpeg")
        XCTAssertEqual([link.stats.requests, link.stats.continued], [2, 1])
    }

    func testAnotherTaskGetsAProcessThatKnowsNothing() async throws {
        let link = link()
        _ = try await send(link, request(["Old task"])).value
        _ = try await send(link, request(["New task"])).value
        XCTAssertNotEqual(claude.prompts[0].launch, claude.prompts[1].launch)
        XCTAssertFalse(claude.prompts[1].text.contains("Old task"))
        XCTAssertFalse(claude.running.contains(claude.prompts[0].launch))
        let spare = await waitUntil { self.claude.running.count == 2 }
        XCTAssertTrue(spare, "the conversation and one process in reserve, no more")
    }

    func testAFullConversationStartsOver() async throws {
        let link = link()
        var chain = try await send(link, request(["First"])).value
        for _ in 2...LiveSocket.maxPictures + 1 {
            chain?.from = 1
            chain = try await send(link, request(["First", "Results"], chain: chain)).value
        }
        XCTAssertEqual(Set(claude.prompts.map(\.launch)).count, 2)
        XCTAssertTrue(claude.prompts.last!.text.contains("First"), "the new conversation has everything")
    }

    // MARK: Interruptions and recovery

    func testNothingOfACancelledReplyReachesTheNextRequest() async throws {
        let link = link { prompt, _ in
            prompt.begin()
            if prompt.number == 1 { prompt.say("click 1 1\nclick 2") }
        }
        let first = send(link, request(["Blue"]))
        _ = await waitUntil { self.lines.all.count == 1 && link.isReady }
        first.cancel()
        let error = await failure(first)
        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(claude.running.contains(1), "the old process is gone at once")
        let second = send(link, request(["Red"]))
        _ = await waitUntil { self.claude.prompts.count == 2 }
        claude.prompts[0].say(" 2\nclick 3 3\n")
        claude.prompts[0].end()
        claude.prompts[1].say("click 9 9")
        claude.prompts[1].end()
        _ = try await second.value
        XCTAssertEqual(lines.all, ["click 1 1", "click 9 9"])
    }

    func testALostProcessIsReplacedAndAnUnansweredRequestSentAgainOnce() async throws {
        let link = link(spare: false) { prompt, claude in
            if prompt.number == 1 { claude.drop(prompt.launch) } else { prompt.answer(["wait 10"]) }
        }
        _ = try await send(link, request(["Go"])).value
        XCTAssertEqual(lines.all, ["wait 10"])
        XCTAssertEqual(claude.prompts.map(\.launch), [1, 2])
        XCTAssertTrue(claude.prompts[1].text.contains("Go"))
    }

    func testARequestWithOutputIsNeverSentAgain() async throws {
        let link = link { prompt, _ in
            prompt.begin()
            prompt.say("click 10 20\nclick")
        }
        let task = send(link, request(["Go"]))
        _ = await waitUntil { self.lines.all.count == 1 }
        claude.drop(1)
        let error = await failure(task) as? ProviderError
        XCTAssertEqual(error, .streamEnded)
        XCTAssertEqual(claude.prompts.count, 1)
        let back = await waitUntil { link.isReady }
        XCTAssertTrue(back, "the next request finds a connection")
    }

    func testANewSignInIsReadByANewProcess() async throws {
        let link = link { prompt, _ in if prompt.number == 1 { prompt.fail(401) } else { prompt.answer(["wait 10"]) } }
        _ = await failure(send(link, request(["Go"])))
        XCTAssertEqual(claude.running, [], "the spare has the old sign-in too")
        let launches = claude.launches.count
        _ = try await send(link, request(["Go"])).value
        XCTAssertGreaterThan(claude.prompts[1].launch, launches)
    }

    func testAHangingProcessIsGivenUp() async {
        let short = ClaudeLink.Timeouts(setup: 60, firstOutput: 60, gap: 60)
        claude.isDeaf = true
        _ = await failure(send(link(short, spare: false), request(["Go"])))
        XCTAssertEqual(claude.running, [])
        claude.isDeaf = false
        let error = await failure(send(link(short, spare: false) { _, _ in }, request(["Go"]))) as? ProviderError
        XCTAssertEqual(error, .timeout)
    }

    func testClosingEndsEveryProcessForGood() async {
        let link = link { _, _ in }
        let task = send(link, request(["Go"]))
        _ = await waitUntil { self.claude.prompts.count == 1 && self.claude.running.count == 2 }
        link.close()
        let error = await failure(task)
        XCTAssertTrue(error is CancellationError)
        link.open()
        XCTAssertEqual(claude.running, [])
        XCTAssertEqual(claude.launches.count, 2)
    }

    // MARK: One-off requests and traces

    func testCheckModelHandsOverOnlyACompleteReply() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["messages": [
            ["role": "system", "content": "RULES"],
            ["role": "user", "content": [["type": "text", "text": "Click"], ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,AA=="]]]],
        ]])
        var request = URLRequest(url: URL(string: "claude-code://anthropic")!)
        request.httpBody = body
        claude.reply = { prompt, _ in
            prompt.begin()
            prompt.say("click 10 20\n")
            prompt.end(prompt.number == 1 ? "max_tokens" : "end_turn")
        }
        let (claude, lines) = (claude, lines)
        for _ in 0..<2 {
            try? await ClaudeCode.read(request, model: "sonnet", effort: "low", first: {}, line: lines.add) { try claude.connect($0) }
        }
        XCTAssertEqual(lines.all, ["click 10 20"])
        XCTAssertEqual(claude.launches, ["RULES", "RULES"])
        XCTAssertEqual(claude.prompts[0].text, "Click")
        XCTAssertEqual(claude.running, [])
    }

    func testTheLogHoldsNumbersAndNamesOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let log = try LiveRunLog(folder: folder)
        let link = link(log: log) { prompt, _ in
            prompt.begin()
            prompt.think()
            prompt.say("type SECRET")
            prompt.end()
        }
        _ = try await link.respond(request(["SECRET"]), steering: nil, log: log, onFirst: {}, onLine: { _ in })
        link.close()
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        XCTAssertFalse(text.contains("SECRET") || text.contains("/tmp") || text.contains("other\""), text)
        for part in ["\"transport\":\"cli\"", "\"host\":\"anthropic\"", "process_ms", "initialize_ms", "encode_ms", "first_output",
                     "first_thought", "thought_tokens", "tokens_per_s", "session_ended"] {
            XCTAssertTrue(text.contains(part), part)
        }
    }
}

/// Whole tasks with Claude as the model: the same loop, checks and Live Mode as with ChatGPT.
@MainActor final class ClaudeTaskTests: XCTestCase {
    private let claude = FakeClaude(), previews = FakeClaude(), events = Collector(), sink = RecordingSink(), desktop = FakeDesktop()
    private let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 100, count: Signature.columns * Signature.rows)))
    private var brain: LiveBrain!

    override func tearDown() async throws { brain?.shutdown() }

    private func start(previews: Bool = false, _ reply: @escaping FakeClaude.Reply) {
        claude.reply = reply
        var options = LiveOptions(config: ProviderConfig(provider: .claude, model: "sonnet", thinking: "low"))
        (options.liveMode, options.previews) = (true, previews)
        let (claude, speculation, events) = (claude, self.previews, events)
        brain = LiveBrain(options: options, key: "", frames: frames, desktop: desktop, sink: sink, log: nil, onEvent: { events.add($0) },
                          reader: { _, _, _, _ in XCTFail("no one-off request") }, agent: { instructions in
            try (instructions.contains("The user is still speaking") ? speculation : claude).connect(instructions)
        })
        brain.start()
    }

    private func finished(line: UInt = #line) async {
        let ended = await waitUntil(5) { !self.brain.isTaskOpen && !self.events.events.isEmpty }
        XCTAssertTrue(ended, line: line)
    }

    func testCommandsRunBeforeTheReplyEndsAndTheTaskGoesOnInItsConversation() async throws {
        start { prompt, _ in
            guard prompt.number == 1 else { return prompt.answer(["done"]) }
            prompt.begin()
            prompt.say("click 100 60\nclick 50 30\nkey ")
        }
        brain.submit("Click both")
        let ran = await waitUntil { self.sink.actions.count == 2 }
        XCTAssertTrue(ran, "two commands of an unfinished reply")
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .click(CGPoint(x: 50, y: 30), count: 1)], "pixels, as given")
        claude.prompts[0].say("tab")
        claude.prompts[0].end()
        await finished()
        XCTAssertTrue(events.saidDone())
        XCTAssertEqual(sink.actions.count, 3)
        XCTAssertEqual(claude.prompts[0].launch, claude.prompts[1].launch)
        XCTAssertTrue(claude.prompts[1].text.contains("Results:"))
        XCTAssertFalse(claude.prompts[1].text.contains("You replied earlier"))
    }

    func testACorrectionVoidsTheOldReplyAndKeepsTheTask() async throws {
        start { prompt, _ in
            prompt.begin()
            if prompt.number == 1 { prompt.say("click 100 60\n") }
        }
        brain.submit("Make it blue")
        _ = await waitUntil { self.sink.actions.count == 1 }
        brain.submit("Actually make it red")
        _ = await waitUntil { self.claude.prompts.count == 2 }
        let (old, new) = (claude.prompts[0], claude.prompts[1])
        old.say("click 1 1\nclick 2 2\n")
        old.end()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions.count, 1)
        XCTAssertNotEqual(old.launch, new.launch)
        XCTAssertTrue(new.text.contains("Make it blue") && new.text.contains("Actually make it red") && new.text.contains("#1 click: sent"))
    }

    func testStopVoidsWhatStillArrives() async throws {
        start { _, _ in }
        brain.submit("Click it")
        _ = await waitUntil { self.claude.prompts.count == 1 }
        brain.stopTask()
        claude.prompts[0].answer(["click 100 60"])
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions, [])
        let gone = await waitUntil { !self.claude.running.contains(1) }
        XCTAssertTrue(gone)
    }

    func testAPreviewHasItsOwnReadOnlyProcessAndCannotAct() async throws {
        previews.reply = { prompt, _ in prompt.answer(["click 100 60", "The title is at the top"]) }
        start(previews: true) { prompt, _ in prompt.answer(["done"]) }
        let up = await waitUntil { self.claude.running.count == 1 && self.previews.running.count == 1 }
        XCTAssertTrue(up, "both are ready before the first words")
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        brain.previewSpeech("Find the title in this document", ticket: ticket, revision: try XCTUnwrap(brain.gate.reviseSpeech(ticket)))
        let asked = await waitUntil { self.previews.prompts.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertTrue(previews.launches[0].contains("no commands or coordinates"))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(claude.prompts.count, 0)
        XCTAssertEqual(sink.actions, [])
        XCTAssertFalse(previews.running.contains(1), "a preview's conversation ends with it")
        brain.shutdown()
        XCTAssertEqual([claude.running, previews.running], [[], []])
    }

    func testThePromptNamesPixels() {
        var options = LiveOptions(config: ProviderConfig(provider: .claude, model: "sonnet"))
        options.liveMode = true
        let prompt = LivePrompt.agent(options, preview: false)
        XCTAssertTrue(prompt.contains("Coordinates are pixels of that image"))
        XCTAssertFalse(prompt.contains("0 to 1000"))
        XCTAssertTrue(prompt.contains("click_label Details"))
    }
}
