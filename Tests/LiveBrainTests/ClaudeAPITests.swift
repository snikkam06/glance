import CoreGraphics
import Foundation
import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

/// Claude with an API key, over a stubbed connection. Nothing here reaches Anthropic.
@MainActor final class ClaudeAPITests: XCTestCase {
    private static let secret = "SECRET server text"

    private func options(_ effort: String? = "low") -> LiveOptions {
        LiveOptions(config: ProviderConfig(provider: .claudeAPI, model: "claude-opus-5-6", apiKey: "test-key", thinking: effort))
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func stream(_ events: [String]) -> String { events.map { "event: x\ndata: \($0)\n\n" }.joined() }
    private func text(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": text]])
        return String(decoding: data, as: UTF8.self)
    }
    private func ending(_ reason: String) -> [String] {
        [#"{"type":"content_block_stop","index":1}"#,
         #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"},"usage":{"output_tokens":9}}"#, #"{"type":"message_stop"}"#]
    }

    private final class Lines: @unchecked Sendable { var all: [String] = [] }

    private func read(_ status: Int, _ body: String) async throws -> (lines: [String], error: ProviderError?) {
        StubProtocol.answer = .http(status, body)
        let request = LiveRequest(options: options(), history: [], frame: makeFrame(id: 1), chain: nil)
        let lines = Lines()
        do {
            try await ClaudeAPI.read(request.http(key: "test-key"), log: nil, session: session(), onFirst: {}, onLine: { lines.all.append($0) })
            return (lines.all, nil)
        } catch { return (lines.all, ProviderError.from(error)) }
    }

    func testThinkingIsLeftAloneUnlessTheBenchmarkTurnsItOff() throws {
        func body(_ effort: String?) throws -> [String: Any] {
            let request = try LiveRequest(options: options(effort), history: [], frame: makeFrame(id: 1), chain: nil).http(key: "test-key")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        }
        XCTAssertNil(try body("low")["thinking"])
        let off = try body("none")
        XCTAssertEqual(off["thinking"] as? [String: String], ["type": "disabled"])
        XCTAssertEqual(off["output_config"] as? [String: String], ["effort": "low"])
        XCTAssertFalse(ClaudeModel.efforts.contains("none"), "never offered in Settings")
    }

    func testARequestGoesToAnthropicWithTheKeyOnlyInItsHeader() throws {
        let history: [[String: Any]] = [["role": "user", "content": "Instruction: open the report"],
                                        ["role": "assistant", "content": "click 10 20"], ["role": "user", "content": "Results:\n#1 click: sent"]]
        var live = LiveRequest(options: options(), history: history, frame: makeFrame(id: 1), chain: nil)
        live.notes = "A note"
        let request = try live.http(key: "test-key")
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("test-key"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["model", "max_tokens", "stream", "messages", "system", "output_config"],
                       "no sampling, tier or thinking settings, which these models reject")
        XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "low")
        let system = try XCTUnwrap((body["system"] as? [[String: Any]])?.first)
        XCTAssertEqual(system["text"] as? String, ClaudeCode.instructions(options(), preview: false))
        XCTAssertEqual((system["cache_control"] as? [String: String])?["type"], "ephemeral")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user"])
        let last = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(last.map { $0["type"] as? String }, ["text", "text", "text", "text", "text", "image"], "note, words, reply, results, caption")
        let source = try XCTUnwrap(last.last?["source"] as? [String: String])
        XCTAssertEqual(source["media_type"], "image/jpeg")
        XCTAssertEqual(source["data"], makeFrame(id: 1).jpeg.base64EncodedString())
    }

    func testTheChatGPTSignInIsNeverSentToAnthropic() {
        let request = LiveRequest(options: options(), history: [], frame: makeFrame(id: 1), chain: nil)
        for key in ["", PlanAccess.reference] {
            XCTAssertThrowsError(try request.http(key: key)) { XCTAssertEqual($0 as? ProviderError, .missingKey) }
        }
    }

    func testLinesArriveAndThinkingIsLeftOut() async throws {
        let reply = try await read(200, stream([
            #"{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":7}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"click 1 1\n"}}"#,
            #"{"type":"ping"}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            text("click 1"), text("0 20\nwa"), text("it 100"),
            #"{"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}"#, text("done")] + ending("end_turn")))
        XCTAssertNil(reply.error)
        XCTAssertEqual(reply.lines, ["click 10 20", "wait 100", "done"])
    }

    func testAnUnfinishedLastLineNeverRuns() async throws {
        let cut = [text("click 10 20\ntype half a sen")]
        let cases: [([String], String)] = [(cut + ending("max_tokens"), "invalid_response"), (cut + ending("refusal"), "refused"),
                                           (cut + ending("something_new"), "invalid_response"), (cut, "stream_ended"),
                                           (cut + [#"{"type":"error","error":{"type":"overloaded_error","message":"\#(Self.secret)"}}"#], "server_error")]
        for (events, code) in cases {
            let reply = try await read(200, stream(events))
            XCTAssertEqual(reply.lines, ["click 10 20"], code)
            XCTAssertEqual(reply.error?.code, code)
            XCTAssertFalse(reply.error?.hint.contains("SECRET") == true)
        }
    }

    func testARejectedRequestIsNamedWithoutServerText() async throws {
        func body(_ type: String, _ details: String = "null") -> String {
            #"{"type":"error","error":{"type":"\#(type)","message":"\#(Self.secret)","details":\#(details)}}"#
        }
        let cases: [(Int, String, String)] = [
            (401, body("authentication_error"), "unauthorized"), (402, body("billing_error"), "quota_exceeded"),
            (403, body("permission_error"), "forbidden"), (404, body("not_found_error"), "model_not_found"),
            (400, body("invalid_request_error"), "invalid_config"), (429, body("rate_limit_error"), "rate_limited"),
            (429, body("rate_limit_error", #"{"error_code":"enforced_spend_limit_reached"}"#), "quota_exceeded"),
            (529, body("overloaded_error"), "server_error"),
        ]
        for (status, body, code) in cases {
            let reply = try await read(status, body)
            XCTAssertEqual(reply.error?.code, code, "\(status)")
            XCTAssertEqual(reply.lines, [])
            XCTAssertFalse(reply.error?.hint.contains("SECRET") == true)
        }
    }

    func testCheckModelTakesPixelsOnly() async throws {
        let marker = VisionMarker.randomUnambiguous()
        let config = ProviderConfig(provider: .claudeAPI, model: "claude-opus-5-6", apiKey: "test-key", thinking: "low")
        let point = try XCTUnwrap((0..<marker.width).lazy.flatMap { x in (0..<marker.height).lazy.map { CGPoint(x: x, y: $0) } }
            .first { marker.accepts($0) })
        StubProtocol.answer = .http(200, stream([text("click \(Int(point.x)) \(Int(point.y))")] + ending("end_turn")))
        let space = try await LiveBrain.checkVision(config: config, marker: marker, session: session())
        XCTAssertEqual(space, .pixels)
    }

    func testATaskRunsItsCommands() async {
        StubProtocol.answer = .http(200, stream([text("key escape\ndone")] + ending("end_turn")))
        let events = Collector(), sink = RecordingSink(), session = session()
        let brain = LiveBrain(options: options(), key: "test-key", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(),
                              sink: sink, log: nil, onEvent: { events.add($0) },
                              reader: { try await ClaudeAPI.read($0, log: $1, session: session, onFirst: $2, onLine: $3) })
        brain.start()
        brain.submit("Close the panel")
        let ran = await waitUntil { events.kinds().contains(.firstDelta) && !sink.actions.isEmpty }
        XCTAssertTrue(ran)
        brain.shutdown()
    }

    func testAPreviewLooksOnlyAndNeverActs() async throws {
        let preview = Lines(), sink = RecordingSink()
        let brain = LiveBrain(options: options(), key: "test-key", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(),
                              sink: sink, log: nil, onEvent: { _ in },
                              reader: { request, _, _, line in
                                  preview.all.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
                                  line("click 10 20")
                              })
        brain.start()
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        brain.previewSpeech("Look at the revenue numbers in the second table and compare them", ticket: ticket,
                            revision: try XCTUnwrap(brain.gate.reviseSpeech(ticket)))
        let asked = await waitUntil { !preview.all.isEmpty }
        XCTAssertTrue(asked)
        XCTAssertTrue(preview.all.first?.contains("no commands or coordinates") == true)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(sink.actions, [])
        brain.shutdown()
    }

    // MARK: The plan and the key

    /// The user chooses who carries the requests and who is billed. Nothing else may differ.
    func testThePlanAndTheKeySendClaudeTheSame() async throws {
        let talk = conversation([[text("click 10 20")] + ending("end_turn"), [text("done")] + ending("end_turn")])
        let claude = FakeClaude()
        claude.reply = { prompt, _ in prompt.answer([prompt.number == 1 ? "click 10 20" : "done"]) }
        var plan = LiveOptions(config: ProviderConfig(provider: .claude, model: "haiku", thinking: "low")), keyed = options()
        (plan.liveMode, keyed.liveMode) = (true, true)
        let link = ClaudeLink { try claude.connect(ClaudeCode.instructions(plan, preview: false)) }
        defer { link.close() }
        var chains: [LiveSocket.Chain?] = [nil, nil]
        for (turn, words) in [["Instruction: Go"], ["Instruction: Go", "Results:\n#1 click: sent"]].enumerated() {
            for (index, transport) in ([link, talk] as [any LiveTransport]).enumerated() {
                chains[index]?.from = 1
                var request = LiveRequest(options: index == 0 ? plan : keyed, history: words.map { ["role": "user", "content": $0] }, frame: makeFrame(id: turn), chain: chains[index])
                request.notes = "A note"
                request.focus = " In front: org.example."
                chains[index] = try await transport.respond(request, steering: nil, log: nil, onFirst: {}, onLine: { _ in })
            }
            let sent = try XCTUnwrap(turns(Server.bodies[turn]).last?["content"] as? NSArray)
            XCTAssertEqual(claude.prompts[turn].blocks as NSArray, sent)
        }
        XCTAssertEqual((Server.bodies[0]["system"] as? [[String: Any]])?.first?["text"] as? String, claude.launches.first)
        XCTAssertEqual(plan.profile, keyed.profile)
        XCTAssertEqual(plan.labelPatience, keyed.labelPatience)
        XCTAssertEqual([plan.maxTurns, plan.maxCommandsPerTurn], [keyed.maxTurns, keyed.maxCommandsPerTurn])
        let preview = LiveRequest(options: keyed, history: [], frame: makeFrame(id: 1), chain: nil)
        var looking = preview
        looking.planningOnly = true
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(looking.http(key: "test-key").httpBody)) as? [String: Any])
        XCTAssertEqual((body["system"] as? [[String: Any]])?.first?["text"] as? String, ClaudeCode.instructions(plan, preview: true))
    }

    // MARK: One conversation for a task

    /// Answers each request in turn and keeps what was sent.
    private final class Server: URLProtocol {
        nonisolated(unsafe) static var bodies: [[String: Any]] = [], replies: [String] = [], delay = 0.0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var data = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
            if let stream = request.httpBodyStream {
                stream.open()
                while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 { data.append(contentsOf: chunk[0..<count]) }
            }
            Self.bodies.append((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
            let body = Self.replies.isEmpty ? "" : Self.replies.removeFirst()
            Thread.sleep(forTimeInterval: Self.delay)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func conversation(_ replies: [[String]], maxPictures: Int = ClaudeCode.maxPictures) -> ClaudeConversation {
        let block = #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#
        (Server.bodies, Server.replies, Server.delay) = ([], replies.map { stream([block] + $0) }, 0)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Server.self]
        return ClaudeConversation(key: "test-key", session: URLSession(configuration: configuration), maxPictures: maxPictures)
    }

    private func ask(_ conversation: ClaudeConversation, _ history: [String], chain: LiveSocket.Chain? = nil, frame: Int) async throws -> LiveSocket.Chain? {
        let turns = history.map { ["role": "user", "content": $0] }
        return try await conversation.respond(LiveRequest(options: options(), history: turns, frame: makeFrame(id: frame), chain: chain),
                                              steering: nil, log: nil, onFirst: {}, onLine: { _ in })
    }

    /// Without the marks that say what to cache, which move on with every request.
    private func turns(_ body: [String: Any]) -> [NSDictionary] {
        (body["messages"] as? [[String: Any]] ?? []).map { turn in
            var turn = turn
            turn["content"] = (turn["content"] as? [[String: Any]])?.map { $0.filter { $0.key != "cache_control" } }
            return turn as NSDictionary
        }
    }

    func testTheNextRequestRepeatsTheConversationExactlyAndAddsOnlyWhatIsNew() async throws {
        let talk = conversation([[text("click 10 20\nkey return")] + ending("end_turn"), [text("done")] + ending("end_turn")])
        var chain = try await ask(talk, ["Instruction: Go"], frame: 1)
        XCTAssertEqual([chain?.lines, chain?.pictures], [2, 1])
        chain?.from = 1
        chain = try await ask(talk, ["Instruction: Go", "Results:\n#1 click: sent"], chain: chain, frame: 2)
        XCTAssertEqual(chain?.pictures, 2)
        let first = turns(Server.bodies[0]), second = turns(Server.bodies[1])
        XCTAssertEqual(second.map { $0["role"] as? String }, ["user", "assistant", "user"])
        XCTAssertEqual(second.first, first.first, "anything else would miss the cache")
        XCTAssertEqual((second[1]["content"] as? [[String: String]])?.first?["text"], "click 10 20\nkey return")
        XCTAssertFalse("\(second[2])".contains("Instruction"), "already told")
        XCTAssertEqual(Server.bodies[0]["system"] as? NSArray, Server.bodies[1]["system"] as? NSArray)
        for body in Server.bodies {
            let marks = (body["messages"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }.map { $0["cache_control"] != nil }
            XCTAssertEqual(marks.filter { $0 }.count, 1)
            XCTAssertEqual(marks.last, true)
        }
    }

    /// Claude Code keeps them too, and Anthropic refuses thinking whose signature does not fit.
    func testTheConversationKeepsSignedThinkingAsItCame() async throws {
        let thought = [#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
                       #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"c2ln"}}"#,
                       #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"bmVk"}}"#,
                       #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#]
        let talk = conversation([thought + [text("click 10"), text(" 20\n")] + ending("end_turn"), [text("done")] + ending("end_turn")])
        let chain = try await ask(talk, ["Go"], frame: 1)
        _ = try await ask(talk, ["Go"], chain: chain, frame: 2)
        XCTAssertEqual(turns(Server.bodies[1])[1]["content"] as? NSArray,
                       [["type": "thinking", "thinking": "", "signature": "c2lnbmVk"], ["type": "text", "text": "click 10 20\n"]])
    }

    func testAnInterruptedOrUnfinishedReplyIsNeverGoneOnFrom() async throws {
        let talk = conversation([[text("click 10 20")] + ending("end_turn"), [text("click 1 1")] + ending("max_tokens"), [text("done")] + ending("end_turn"),
                                 [text("click 2 2")] + ending("end_turn"), [text("done")] + ending("end_turn")])
        let chain = try await ask(talk, ["Go"], frame: 1)
        do {
            _ = try await ask(talk, ["Go"], chain: chain, frame: 2)
            XCTFail("a cut reply is an error")
        } catch {}
        _ = try await ask(talk, ["Go"], chain: chain, frame: 3)
        XCTAssertEqual(turns(Server.bodies[2]).count, 1, "the old chain is void")
        Server.delay = 0.1
        let cancelled = Task { try await self.ask(talk, ["Go"], frame: 4) }
        try await Task.sleep(nanoseconds: 30_000_000)
        cancelled.cancel()
        _ = try? await cancelled.value
        _ = try await ask(talk, ["Other"], frame: 5)
        XCTAssertFalse("\(turns(Server.bodies.last!))".contains("click 2 2"))
    }

    func testAFullConversationStartsOverAndAClosedOneSendsNothing() async throws {
        let talk = conversation(Array(repeating: [text("click 10 20")] + ending("end_turn"), count: 3), maxPictures: 2)
        var chain = try await ask(talk, ["Go"], frame: 1)
        chain = try await ask(talk, ["Go"], chain: chain, frame: 2)
        chain = try await ask(talk, ["Go"], chain: chain, frame: 3)
        XCTAssertEqual(Server.bodies.map { turns($0).count }, [1, 3, 1])
        XCTAssertEqual(chain?.pictures, 1)
        talk.close()
        do {
            _ = try await ask(talk, ["Go"], frame: 4)
            XCTFail("closed")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(Server.bodies.count, 3)
    }
}
