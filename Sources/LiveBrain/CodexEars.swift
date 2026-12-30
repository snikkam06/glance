import Foundation
import Providers

/// Has the Codex CLI pass a question about sound to GPT-6.3 Astra, on the ChatGPT plan the user has signed in to there.
/// OpenAI takes no audio with Glance's own ChatGPT sign-in, but does from Codex.
///
/// Codex is a coding agent, and a clip can say anything. So it gets no tools worth having: no shell, files, network,
/// plugins, MCP servers, hooks or other agents, whatever the user's own configuration allows. Each question is a process
/// and a conversation of its own that Codex does not save. Anything but an answer in text ends it.
public struct CodexEars: Sendable {
    typealias Object = [String: Any]
    public enum Status: Equatable, Sendable {
        case ready, missing, signedOut, outdated, failed

        /// What the user can do about it. Nil when nothing is needed.
        public var help: String? {
            switch self {
            case .ready: return nil
            case .missing: return "Install Codex CLI and run codex login"
            case .signedOut: return "Run codex login and choose ChatGPT"
            case .outdated: return "Run codex update"
            case .failed: return "Codex did not answer. Run codex once to see why"
            }
        }
    }

    private struct Unavailable: Error { let status: Status }
    static let failure = ProviderError.invalidResponse("Codex could not complete the request.")

    let connect: @Sendable () throws -> any AgentChannel
    var patience = 120.0

    public init() { self.init { try AgentProcess(.codex()) } }
    init(connect: @escaping @Sendable () throws -> any AgentChannel) { self.connect = connect }

    /// Whether Codex is there, signed in with ChatGPT, and offers Astra with sound. Asks no model.
    public func status() async -> Status {
        do {
            return try await talk(within: min(patience, 15)) { _ in Status.ready }
        } catch let error as Unavailable {
            return error.status
        } catch ProviderError.invalidConfig {
            return .missing
        } catch {
            return .failed
        }
    }

    /// `content` is that of a Responses message.
    func ask(_ content: [Object], instructions: String, effort: String, tier: String) async throws -> String {
        let input = try content.map(Self.input)
        do {
            return try await talk(within: patience) { try await $0.answer(input, instructions: instructions, effort: effort, tier: tier) }
        } catch let error as Unavailable {
            throw ProviderError.invalidConfig("Codex is not ready. " + (error.status.help ?? "") + ".")
        }
    }

    private static func input(_ part: Object) throws -> Object {
        if let text = part["text"] as? String { return ["type": "text", "text": text] }
        if let url = part["audio_url"] as? String { return ["type": "audio", "url": url] }
        if let url = part["image_url"] as? String { return ["type": "image", "url": url, "detail": "high"] }
        throw failure
    }

    private func talk<T: Sendable>(within seconds: Double, _ body: @Sendable (Conversation) async throws -> T) async throws -> T {
        let channel = try connect(), late = Flag()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            late.set()
            channel.close()
        }
        defer {
            timer.cancel()
            channel.close()
        }
        return try await withTaskCancellationHandler {
            do {
                try await channel.opened()
                let conversation = Conversation(channel: channel)
                try await conversation.begin()
                return try await body(conversation)
            } catch {
                try Task.checkCancellation()
                throw late.isSet ? ProviderError.timeout : error
            }
        } onCancel: { channel.close() }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    // MARK: Conversation

    /// Codex's app-server protocol: one JSON object per line. Used by one task at a time.
    private final class Conversation: @unchecked Sendable {
        private let channel: any AgentChannel
        private var calls = 0

        init(channel: any AgentChannel) { self.channel = channel }

        private func send(_ message: Object) async throws {
            try await channel.send(String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self))
        }

        private func receive() async throws -> Object {
            let line = try await channel.receive()
            guard let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object else { throw CodexEars.failure }
            // Codex asks for approvals and input this way. There is nobody to give them.
            if message["method"] != nil, message["id"] != nil { throw CodexEars.failure }
            return message
        }

        private func call(_ method: String, _ params: Object) async throws -> Object {
            calls += 1
            let id = calls
            try await send(["id": id, "method": method, "params": params])
            while true {
                let message = try await receive()
                guard message["id"] as? Int == id else { continue }
                guard let result = message["result"] as? Object else { throw CodexEars.failure }
                return result
            }
        }

        func begin() async throws {
            _ = try await call("initialize", ["clientInfo": ["name": "glance", "title": "Glance", "version": "1"],
                                              "capabilities": ["experimentalApi": true]])
            try await send(["method": "initialized"])
            // Signed in with an API key, Codex would bill that key.
            let account = try await call("account/read", ["refreshToken": false])["account"] as? Object
            guard account?["type"] as? String == "chatgpt" else { throw Unavailable(status: .signedOut) }
            let models = try await call("model/list", [:])["data"] as? [Object] ?? []
            guard models.contains(where: {
                $0["model"] as? String == Hearing.model.id && ($0["inputModalities"] as? [String])?.contains("audio") == true
            }) else { throw Unavailable(status: .outdated) }
        }

        func answer(_ input: [Object], instructions: String, effort: String, tier: String) async throws -> String {
            // The user's own servers can only be turned off by name.
            guard let config = try await call("config/read", ["includeLayers": false])["config"] as? Object else { throw CodexEars.failure }
            let servers = (config["mcp_servers"] as? Object ?? [:]).mapValues { _ in ["enabled": false] }
            let started = try await call("thread/start", [
                "model": Hearing.model.id, "modelProvider": "openai", "serviceTier": tier, "cwd": channel.folder,
                "approvalPolicy": "never", "sandbox": "read-only", "ephemeral": true, "environments": [Any](),
                "baseInstructions": instructions, "config": CodexEars.restrictions.merging(["mcp_servers": servers]) { $1 },
            ])
            let sandbox = started["sandbox"] as? Object
            guard let thread = (started["thread"] as? Object)?["id"] as? String, started["model"] as? String == Hearing.model.id,
                  started["modelProvider"] as? String == "openai", started["approvalPolicy"] as? String == "never",
                  sandbox?["type"] as? String == "readOnly", sandbox?["networkAccess"] as? Bool != true else { throw CodexEars.failure }
            calls += 1
            let id = calls
            try await send(["id": id, "method": "turn/start", "params": ["threadId": thread, "effort": effort, "input": input] as Object])
            var answer = ""
            while true {
                let message = try await receive()
                if message["id"] as? Int == id, message["result"] == nil { throw CodexEars.failure }
                let method = message["method"] as? String ?? "", params = message["params"] as? Object ?? [:]
                switch method {
                case "item/started", "item/completed":
                    let item = params["item"] as? Object
                    switch item?["type"] as? String {
                    case "userMessage", "reasoning": break
                    case "agentMessage":
                        // The last one is the answer; what comes before it is progress.
                        if method == "item/completed", let text = item?["text"] as? String, !text.isEmpty { answer = text }
                    default: throw CodexEars.failure
                    }
                case "mcpServer/startupStatus/updated": throw CodexEars.failure
                case "turn/completed":
                    let turn = params["turn"] as? Object
                    guard turn?["status"] as? String == "completed" else { throw CodexEars.problem(turn?["error"] as? Object) }
                    return answer
                default: break
                }
            }
        }
    }

    /// Set for the conversation, where Codex passes over a feature that it does not have, or no longer has.
    static var restrictions: Object {
        let features = ["apps", "plugins", "remote_plugin", "hooks", "shell_tool", "unified_exec", "shell_snapshot", "view_image", "code_mode",
                        "code_mode_only", "code_mode_host", "multi_agent", "multi_agent_v2", "goals", "memories", "image_generation", "browser_use",
                        "browser_use_external", "in_app_browser", "computer_use", "tool_suggest", "sleep_tool"]
        return ["features": Dictionary(uniqueKeysWithValues: features.map { ($0, false) }), "agents": ["enabled": false],
                "web_search": "disabled", "project_doc_max_bytes": 0, "skills": ["include_instructions": false],
                "include_environment_context": false, "include_permissions_instructions": false, "include_apps_instructions": false]
    }

    /// Codex's own words never get past here.
    static func problem(_ error: Object?) -> ProviderError {
        let info = error?["codexErrorInfo"]
        if let kind = info as? String {
            switch kind {
            case "usageLimitExceeded": return .invalidConfig("The ChatGPT plan has reached its Codex limit for now.")
            case "rateLimitExceeded": return .rateLimited(retryAfter: nil)
            case "serverOverloaded", "internalServerError": return .server(status: 503)
            case "unauthorized": return .invalidConfig("Codex is signed out. Run codex login.")
            case "modelNotFound": return .modelNotFound
            default: return failure
            }
        }
        // The other kinds are objects, for a connection that failed on its way.
        return info is Object ? .network : failure
    }
}
