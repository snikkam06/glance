import Foundation
import Providers
@testable import LiveBrain

/// Claude Code's streaming mode in memory, with the messages version 2.1.322 was seen to send. No process, network or account.
final class FakeClaude: @unchecked Sendable {
    typealias Object = [String: Any]
    typealias Reply = @Sendable (Prompt, FakeClaude) -> Void

    struct Prompt: @unchecked Sendable {
        let number: Int, blocks: [Object], channel: Channel
        var launch: Int { channel.number }
        var text: String { blocks.compactMap { $0["text"] as? String }.joined() }
        var pictures: Int { blocks.filter { $0["type"] as? String == "image" }.count }

        func stream(_ event: Object) { channel.push(["type": "stream_event", "event": event, "parent_tool_use_id": NSNull(), "session_id": "s"]) }
        func begin(_ id: String? = nil) {
            stream(["type": "message_start", "message": ["id": id ?? "msg-\(number)"]])
            stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]])
        }
        func think() { stream(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "SECRET"]]) }
        func say(_ text: String) { stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]]) }
        func callTool() { stream(["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "name": "SECRET"]]) }
        func askPermission() { channel.push(["type": "control_request", "request_id": "p", "request": ["subtype": "can_use_tool"]]) }
        func retry(_ status: Int, attempt: Int = 1) {
            channel.push(["type": "system", "subtype": "api_retry", "attempt": attempt, "error_status": status, "error": "SECRET"])
        }
        func end(_ reason: String = "end_turn") {
            stream(["type": "message_delta", "delta": ["stop_reason": reason]])
            stream(["type": "message_stop"])
            channel.push(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "click 666 666"]]]])
            channel.push(["type": "result", "subtype": "success", "is_error": false, "stop_reason": reason, "result": "click 666 666", "usage": [
                "input_tokens": 10, "cache_read_input_tokens": 64, "cache_creation_input_tokens": 26, "output_tokens": 5,
                "output_tokens_details": ["thinking_tokens": 2]] as Object])
        }
        /// As the CLI really reports a failure: assistant text, and a result that calls itself a success.
        func fail(_ status: Int?, text: String = "click 1 1") {
            channel.push(["type": "assistant", "error": "authentication_failed", "message": ["model": "<synthetic>", "content": [["type": "text", "text": text]]]])
            channel.push(["type": "result", "subtype": "success", "is_error": true, "stop_reason": "stop_sequence", "result": text,
                          "api_error_status": status.map { $0 as Any } ?? NSNull()])
        }
        func answer(_ lines: [String]) {
            begin()
            say(lines.joined(separator: "\n"))
            end()
        }
    }

    final class Channel: AgentChannel, @unchecked Sendable {
        let number: Int, instructions: String, folder = "/tmp/claude"
        private let server: FakeClaude
        private let stream: AsyncThrowingStream<String, Error>, input: AsyncThrowingStream<String, Error>.Continuation
        fileprivate init(_ server: FakeClaude, number: Int, instructions: String) {
            (self.server, self.number, self.instructions) = (server, number, instructions)
            (stream, input) = AsyncThrowingStream<String, Error>.makeStream()
        }
        func opened() async throws {}
        func send(_ text: String) async throws { server.receive(text, on: self) }
        func receive() async throws -> String {
            for try await text in stream { return text }
            throw ProviderError.streamEnded
        }
        func push(_ object: Object) { push(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
        func push(_ text: String) { input.yield(text) }
        func close() {
            input.finish(throwing: ProviderError.streamEnded)
            server.didClose(self)
        }
    }

    static let plan: Object = ["subscriptionType": "Claude Pro", "apiProvider": "firstParty", "email": "SECRET"]
    static let models: [Object] = [
        ["value": "default", "displayName": "Default (recommended)", "description": "Opus 5.5 · Best", "supportedEffortLevels": ["low"]],
        ["value": "opus", "displayName": "Opus", "description": "Opus 5.5 · Best for everyday, complex tasks", "supportedEffortLevels": ["low", "high"]],
        ["value": "sonnet", "displayName": "Sonnet", "description": "Sonnet 5.5 · Efficient", "supportedEffortLevels": ["low", "medium"]],
        ["value": "plain", "displayName": "Plain"],
    ]

    private let lock = NSLock()
    private var channels: [Channel] = [], live: Set<Int> = [], list: [Prompt] = []
    var reply: Reply = { _, _ in }
    var account = FakeClaude.plan
    /// Never says hello.
    var isDeaf = false
    var keySource = "none", tools: [String] = []

    func connect(_ instructions: String = "") throws -> any AgentChannel {
        lock.withLock {
            let channel = Channel(self, number: channels.count + 1, instructions: instructions)
            channels.append(channel)
            live.insert(channel.number)
            return channel
        }
    }
    var prompts: [Prompt] { lock.withLock { list } }
    var launches: [String] { lock.withLock { channels.map(\.instructions) } }
    var running: Set<Int> { lock.withLock { live } }
    func drop(_ number: Int) { lock.withLock { channels[number - 1] }.close() }

    fileprivate func didClose(_ channel: Channel) { lock.withLock { _ = live.remove(channel.number) } }

    fileprivate func receive(_ text: String, on channel: Channel) {
        let message = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object
        if message["type"] as? String == "control_request" {
            guard !isDeaf else { return }
            channel.push(["type": "system", "subtype": "ui_invalidate"])
            return channel.push(["type": "control_response", "response": ["subtype": "success", "request_id": message["request_id"]!,
                                                                          "response": ["account": account, "models": Self.models]] as Object])
        }
        let prompt = lock.withLock { () -> Prompt in
            let prompt = Prompt(number: list.count + 1, blocks: (message["message"] as! Object)["content"] as! [Object], channel: channel)
            list.append(prompt)
            return prompt
        }
        channel.push(["type": "system", "subtype": "init", "apiKeySource": keySource, "tools": tools])
        reply(prompt, self)
    }
}
