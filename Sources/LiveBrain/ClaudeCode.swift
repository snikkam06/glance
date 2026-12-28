import Foundation
import Providers

/// The models and effort levels Claude Code offers the signed-in account.
public struct ClaudeCatalog: Equatable, Sendable {
    public struct Model: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let efforts: [String]
    }
    public let models: [Model]

    /// Starts the CLI, reads what it says about itself and ends it. Sends no prompt, so it uses nothing of the plan.
    public static func load() async throws -> ClaudeCatalog {
        try await load { try AgentProcess(.claude(instructions: "Reply with OK.")) }
    }

    static func load(connect: @escaping @Sendable () throws -> any AgentChannel) async throws -> ClaudeCatalog {
        let link = ClaudeLink(continues: false, connect: connect)
        defer { link.close() }
        return try await link.catalog()
    }
}

/// What Glance knows of the messages of Claude Code's streaming mode, and the one-off kind of request.
enum ClaudeCode {
    typealias Object = [String: Any]
    static let failure = ProviderError.invalidResponse("Claude Code could not complete the request. Run claude update, then check Claude again.")
    static let signedOut = ProviderError.invalidConfig("Sign in to Claude by running claude auth login in Terminal, then check Claude again.")
    static let billed = ProviderError.invalidConfig("Claude Code is not using a Claude plan. Run claude auth login with your plan, then check Claude again.")

    /// What a new process says about itself, before it is given anything. Anything but a Claude plan ends here: a key or
    /// a cloud provider would be billed separately.
    static func catalog(_ hello: Object) throws -> ClaudeCatalog {
        guard let account = hello["account"] as? Object, let models = hello["models"] as? [Object] else { throw failure }
        let key = account["apiKeySource"] as? String ?? "none", provider = account["apiProvider"] as? String ?? "firstParty"
        guard key == "none", provider == "firstParty" else { throw billed }
        guard (account["subscriptionType"] as? String)?.isEmpty == false else {
            throw account["tokenSource"] as? String ?? "none" == "none" ? signedOut : billed
        }
        return ClaudeCatalog(models: models.compactMap { model in
            // "default" only repeats one of the others.
            guard let id = model["value"] as? String, id != "default", let title = model["displayName"] as? String else { return nil }
            // "Opus 5.5 · Best for …" says which version the short name stands for.
            let version = (model["description"] as? String)?.components(separatedBy: " · ").first ?? ""
            return .init(id: id, name: version.hasPrefix(title) && version.count < 40 ? version : title,
                         efforts: model["supportedEffortLevels"] as? [String] ?? [])
        })
    }

    /// Server text never gets past here.
    static func problem(status: Int?, overLimit: Bool) -> ProviderError {
        switch status {
        case 401: return signedOut
        case 403, 404: return .invalidConfig("Your Claude account cannot use this model. Choose another one in Settings.")
        case 429: return overLimit ? .quotaExceeded : .rateLimited(retryAfter: nil)
        case let status? where (500..<600).contains(status): return .server(status: status)
        case let status?: return .badRequest(status: status)
        case nil: return overLimit ? .quotaExceeded : failure
        }
    }

    static func image(_ base64: String) -> Object {
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": base64]]
    }

    /// A Chat Completions body as instructions and the content of one message.
    static func parts(_ data: Data) throws -> (instructions: String, content: [Object]) {
        guard let body = try JSONSerialization.jsonObject(with: data) as? Object,
              let messages = body["messages"] as? [Object] else { throw failure }
        var instructions = "", content: [Object] = []
        for message in messages {
            if message["role"] as? String == "system", let text = message["content"] as? String {
                instructions += text
                continue
            }
            for part in message["content"] as? [Object] ?? [["text": message["content"] as Any]] {
                if let text = part["text"] as? String {
                    content.append(["type": "text", "text": text])
                } else if let url = (part["image_url"] as? Object)?["url"] as? String, url.hasPrefix("data:image/jpeg;base64,") {
                    content.append(image(String(url.dropFirst("data:image/jpeg;base64,".count))))
                } else { throw failure }
            }
        }
        guard content.contains(where: { $0["type"] as? String == "image" }) else { throw failure }
        return (instructions, content)
    }

    /// One request in a process of its own, as Check Model needs it. Its lines are handed over once the reply is complete.
    static func read(_ request: URLRequest, model: String, effort: String?, first: () -> Void, line: (String) -> Void,
                     connect: (@Sendable (_ instructions: String) throws -> any AgentChannel)? = nil) async throws {
        guard let data = request.httpBody else { throw failure }
        let (instructions, content) = try parts(data)
        let link = ClaudeLink(continues: false) {
            try connect?(instructions) ?? AgentProcess(.claude(model: model, effort: effort, instructions: instructions))
        }
        defer { link.close() }
        var lines: [String] = []
        try await link.ask(content, onFirst: first) { lines.append($0) }
        try Task.checkCancellation()
        lines.forEach(line)
    }
}

/// What Claude is told. The user's plan and their API key differ only in who carries it and who is billed, so both take
/// the instructions, the messages and the length of a conversation from here.
extension ClaudeCode {
    /// Pictures one conversation holds before it starts over. They are read from the prompt cache, so more of them cost
    /// little time, while a conversation that starts over has forgotten what it saw.
    static let maxPictures = 12

    static func instructions(_ options: LiveOptions, preview: Bool) -> String { LivePrompt.agent(options, preview: preview) }
}

extension LiveRequest {
    /// The content of one message to Claude: what is new since `chain`, or the whole context.
    func claudeContent(chain: LiveSocket.Chain?) -> [[String: Any]] {
        blocks(chain: chain).map { block in (block["data"] as? String).map(ClaudeCode.image) ?? block }
    }
}
