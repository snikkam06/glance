import Foundation
import Providers
@testable import LiveBrain

/// An ACP server in memory that behaves as Antigravity CLI 1.6.4 was seen to. No process, network or account.
final class FakeAgent: @unchecked Sendable {
    typealias Object = [String: Any]
    typealias Reply = @Sendable (Prompt, FakeAgent) -> Void

    struct Prompt: @unchecked Sendable {
        let number: Int, session: String, blocks: [Object]
        fileprivate let id: Int, channel: Channel
        var launch: Int { channel.number }
        var text: String { blocks.compactMap { $0["text"] as? String }.joined() }
        var pictures: Int { blocks.filter { $0["type"] as? String == "image" }.count }

        private func update(_ fields: Object) {
            channel.push(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": session, "update": fields]])
        }
        func think() { update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "SECRET"]]) }
        func say(_ text: String, message: String? = nil) {
            update(["sessionUpdate": "agent_message_chunk", "messageId": message ?? "step-\(number)", "content": ["type": "text", "text": text]])
        }
        func callTool() { update(["sessionUpdate": "tool_call", "toolCallId": "t", "title": "SECRET"]) }
        func askPermission() {
            channel.push(["jsonrpc": "2.0", "id": "p1", "method": "session/request_permission", "params": ["sessionId": session]])
        }
        func end(_ reason: String = "end_turn") {
            channel.push(["jsonrpc": "2.0", "id": id, "result": ["stopReason": reason, "usage": [
                "inputTokens": 100, "outputTokens": 5, "thoughtTokens": 2, "cachedReadTokens": 64]] as Object])
        }
        func fail(_ code: Int) { channel.push(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": "SECRET"]]) }
        func answer(_ lines: [String]) {
            say(lines.joined(separator: "\n"))
            end()
        }
    }

    final class Channel: AgentChannel, @unchecked Sendable {
        let number: Int, instructions: String, folder = "/tmp/agent"
        private let server: FakeAgent
        private let stream: AsyncThrowingStream<String, Error>, input: AsyncThrowingStream<String, Error>.Continuation
        fileprivate init(_ server: FakeAgent, number: Int, instructions: String) {
            (self.server, self.number, self.instructions) = (server, number, instructions)
            (stream, input) = AsyncThrowingStream<String, Error>.makeStream()
        }
        func opened() async throws {}
        func send(_ text: String) async throws { server.receive(text, on: self) }
        func receive() async throws -> String {
            for try await text in stream { return text }
            throw ProviderError.streamEnded
        }
        func push(_ object: Object) { input.yield(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
        func close() {
            input.finish(throwing: ProviderError.streamEnded)
            server.didClose(self)
        }
    }

    private let lock = NSLock()
    private var channels: [Channel] = [], live: Set<Int> = [], list: [Prompt] = [], log: [(launch: Int, message: Object)] = []
    private var sessions: [String: (model: String, level: String)] = [:]
    var reply: Reply = { _, _ in }
    /// Methods that never get an answer, and an error code for `session/new`.
    var silent: Set<String> = [], refusal: Int?
    /// The server says yes to a change and leaves the setting as it was.
    var ignoresSettings = false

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
    var running: Int { lock.withLock { live.count } }
    func drop() { lock.withLock { channels.filter { live.contains($0.number) } }.forEach { $0.close() } }
    /// What was sent with this method, oldest first.
    func sent(_ method: String) -> [Object] {
        lock.withLock { log.compactMap { $0.message["method"] as? String == method ? $0.message["params"] as? Object ?? [:] : nil } }
    }
    func sessions(_ method: String) -> [String] { sent(method).compactMap { $0["sessionId"] as? String } }
    var refusals: [Int] { lock.withLock { log.compactMap { ($0.message["error"] as? Object)?["code"] as? Int } } }

    fileprivate func didClose(_ channel: Channel) { lock.withLock { _ = live.remove(channel.number) } }

    private func options(_ session: String) -> Object {
        let now = sessions[session] ?? ("gemini-other", "high")
        return ["configOptions": [
            ["id": "model", "currentValue": now.model, "options": [["name": "Gemini Other", "value": "gemini-other"], ["name": "Gemini Helium", "value": "gemini-helium"]]],
            ["id": "thought_level", "currentValue": now.level, "options": [["name": "Low", "value": "low"], ["name": "High", "value": "high"]]]
        ] as [Object]]
    }

    fileprivate func receive(_ text: String, on channel: Channel) {
        let message = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object
        let method = message["method"] as? String, params = message["params"] as? Object ?? [:]
        lock.withLock { log.append((channel.number, message)) }
        guard let id = message["id"] as? Int, let method, !silent.contains(method) else { return }
        func answer(_ result: Object) { channel.push(["jsonrpc": "2.0", "id": id, "result": result]) }
        switch method {
        case "initialize": answer(["protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true]]])
        case "session/new":
            if let refusal { return channel.push(["jsonrpc": "2.0", "id": id, "error": ["code": refusal, "message": "SECRET"]]) }
            let result = lock.withLock { () -> Object in
                let session = "s\(sessions.count + 1)"
                sessions[session] = ("gemini-other", "high")
                return options(session).merging(["sessionId": session]) { $1 }
            }
            answer(result)
        case "session/set_config_option":
            let session = params["sessionId"] as! String, value = params["value"] as! String
            answer(lock.withLock {
                if !ignoresSettings {
                    if params["configId"] as? String == "model" { sessions[session]?.model = value } else { sessions[session]?.level = value }
                }
                return options(session)
            })
        case "session/prompt":
            let prompt = lock.withLock { () -> Prompt in
                let prompt = Prompt(number: list.count + 1, session: params["sessionId"] as! String, blocks: params["prompt"] as! [Object], id: id, channel: channel)
                list.append(prompt)
                return prompt
            }
            reply(prompt, self)
        default: answer([:])
        }
    }
}
