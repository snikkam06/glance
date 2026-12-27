import Foundation
import Providers

public struct GeminiCatalog: Sendable {
    public struct Choice: Identifiable, Sendable {
        public let id: String
        public let name: String
    }
    public let models: [Choice]
    public let levels: [Choice]
    public let model: String
    public let thinking: String?

    public static func load(model: String?) async throws -> GeminiCatalog {
        try await Antigravity.perform(data: nil, model: model, thinking: nil, timeout: 20).catalog
    }
}

/// What every ACP conversation with the Antigravity CLI shares, and the one-off kind: a process for a single exchange,
/// whose text reaches the command parser only once it is complete. It loads the catalog and runs Check Model. A task
/// uses the lasting `AntigravityLink`.
enum Antigravity {
    typealias Object = [String: Any]
    static let failure = ProviderError.invalidResponse("Antigravity could not complete the request. Check your CLI version and Google sign-in.")
    static let missingSession = -32002
    static let missingLogin = -32000

    /// Server text never gets past here.
    static func problem(_ error: Object) -> ProviderError {
        error["code"] as? Int == missingLogin
            ? .invalidConfig("Sign in with Google using agy acp --login, then check Gemini again.") : failure
    }

    static func checkHello(_ hello: Object) throws {
        guard hello["protocolVersion"] as? Int == 1,
              let capabilities = hello["agentCapabilities"] as? Object,
              (capabilities["promptCapabilities"] as? Object)?["image"] as? Bool == true else { throw failure }
    }

    /// The options of one session, as the server last reported them.
    struct Settings {
        private var options: [Object]

        init(_ session: Object) throws {
            guard let options = session["configOptions"] as? [Object] else { throw failure }
            self.options = options
        }

        private func option(_ key: String) -> Object? { options.first { $0["id"] as? String == key } }
        func current(_ key: String) -> String? { option(key)?["currentValue"] as? String }
        func choices(_ key: String) -> [GeminiCatalog.Choice] {
            let values = option(key)?["options"] as? [Object] ?? []
            return values.flatMap { $0["options"] as? [Object] ?? [$0] }.compactMap {
                guard let id = $0["value"] as? String, let name = $0["name"] as? String else { return nil }
                return .init(id: id, name: name)
            }
        }
        var models: [GeminiCatalog.Choice] { choices("model").filter { $0.name.lowercased().hasPrefix("gemini") } }

        /// The model first: changing it can replace both the available levels and the current level. Nil when all is set.
        func nextChange(model: String, thinking: String?) throws -> (key: String, value: String)? {
            if current("model") != model {
                guard models.contains(where: { $0.id == model }) else {
                    throw ProviderError.invalidConfig("Gemini model unavailable. Refresh models and choose again.")
                }
                return ("model", model)
            }
            guard let thinking, current("thought_level") != thinking else { return nil }
            guard choices("thought_level").contains(where: { $0.id == thinking }) else {
                throw ProviderError.invalidConfig("Thinking level unavailable. Refresh models and choose again.")
            }
            return ("thought_level", thinking)
        }

        /// Takes over the server's answer to a change, which must show it.
        mutating func confirm(_ result: Object, _ key: String, _ value: String) throws {
            self = try Settings(result)
            guard current(key) == value else { throw failure }
        }

        func isSet(model: String, thinking: String?) -> Bool {
            current("model") == model && current("thought_level") == thinking
        }
    }

    static let agent = """
    ---
    name: glance-vision
    description: Return Glance screen commands as plain text
    tools: []
    excludeDefaultComponents: true
    commandExecutionPolicy: "off"
    ---
    Interpret the supplied screenshot using the Glance instructions. Never use tools.
    Return only command lines without explanations or Markdown.
    """

    static func prompt(_ data: Data) throws -> [Object] {
        guard let body = try JSONSerialization.jsonObject(with: data) as? Object,
              let messages = body["messages"] as? [Object] else { throw failure }
        var blocks: [Object] = []
        for message in messages {
            let parts = message["content"] as? [Object] ?? [["text": message["content"] as Any]]
            for part in parts {
                if let text = part["text"] as? String {
                    blocks.append(["type": "text", "text": text])
                } else if let url = (part["image_url"] as? Object)?["url"] as? String,
                          url.hasPrefix("data:image/jpeg;base64,") {
                    blocks.append(["type": "image", "mimeType": "image/jpeg", "data": String(url.dropFirst("data:image/jpeg;base64,".count))])
                } else { throw failure }
            }
        }
        guard blocks.contains(where: { $0["type"] as? String == "image" }) else { throw failure }
        return blocks
    }

    // Serialize launch with cancellation so a stopped turn cannot start a late CLI process.
    private final class Child: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var stopped = false

        func start() throws {
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                try process.run()
            }
        }

        func stop() {
            lock.withLock {
                stopped = true
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    static func read(_ request: URLRequest, model: String, thinking: String?, first: @escaping @Sendable () -> Void, line: (String) -> Void) async throws {
        guard let data = request.httpBody else { throw failure }
        let reply = try await perform(data: data, model: model, thinking: thinking, timeout: request.timeoutInterval, first: first).reply
        try Task.checkCancellation()
        var assembler = LiveLineAssembler()
        for command in assembler.push(reply) + assembler.flush() {
            try Task.checkCancellation()
            line(command)
        }
    }

    struct Response: Sendable {
        let catalog: GeminiCatalog
        let reply: String
    }

    static func perform(data: Data?, model: String?, thinking: String?, timeout: TimeInterval,
                        first: @escaping @Sendable () -> Void = {}) async throws -> Response {
        let path = try AgentProcess.locate()
        let child = Child()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try run(child, executable: path, data: data, model: model, thinking: thinking, timeout: timeout, first: first)
                    })
                }
            }
        } onCancel: {
            child.stop()
        }
    }

    private static func run(_ child: Child, executable: String, data: Data?, model: String?, thinking: String?, timeout: TimeInterval,
                            first: () -> Void) throws -> Response {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agents = root.appendingPathComponent(".agents/agents")
        try files.createDirectory(at: agents, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        try agent.write(to: agents.appendingPathComponent("glance-vision.md"), atomically: true, encoding: .utf8)
        let process = child.process
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["acp", "--agent", "glance-vision", "--sandbox", "--disable-telemetry", "--log-file", "/dev/null"]
        process.environment = ["HOME": files.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                               "TMPDIR": files.temporaryDirectory.path, "LANG": "en_US.UTF-8"]
        process.currentDirectoryURL = root
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try child.start()
        let deadline = DispatchWorkItem { child.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            deadline.cancel()
            try? input.fileHandleForWriting.close()
            child.stop()
        }
        var buffer = Data()
        return try exchange(cwd: root.path, data: data, model: model, thinking: thinking, send: { object in
            var packet = try JSONSerialization.data(withJSONObject: object)
            packet.append(10)
            try input.fileHandleForWriting.write(contentsOf: packet)
        }, receive: {
            while buffer.count < 4_194_304 {
                if let end = buffer.firstIndex(of: 10) {
                    let packet = buffer[..<end]
                    buffer.removeSubrange(...end)
                    guard let object = try JSONSerialization.jsonObject(with: packet) as? Object else { throw failure }
                    return object
                }
                let bytes = output.fileHandleForReading.availableData
                guard !bytes.isEmpty else { throw failure }
                buffer.append(bytes)
            }
            throw failure
        }, first: first)
    }

    static func exchange(cwd: String, data: Data?, model requested: String?, thinking: String?, send: (Object) throws -> Void, receive: () throws -> Object,
                         first: () -> Void = {}) throws -> Response {
        var reply = "", session = ""
        func call(_ id: Int, _ method: String, _ params: Object) throws -> Object {
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            while true {
                let packet = try receive()
                if let name = packet["method"] as? String {
                    if let incoming = packet["id"] {
                        try send(["jsonrpc": "2.0", "id": incoming, "error": ["code": -32601, "message": "Unsupported"]])
                        throw failure
                    }
                    guard name == "session/update", let params = packet["params"] as? Object,
                          let update = params["update"] as? Object else { continue }
                    switch update["sessionUpdate"] as? String {
                    case "tool_call", "tool_call_update": throw failure
                    case "agent_message_chunk":
                        guard method == "session/prompt", params["sessionId"] as? String == session,
                              let content = update["content"] as? Object, content["type"] as? String == "text",
                              let text = content["text"] as? String else { throw failure }
                        if reply.isEmpty, !text.isEmpty { first() }
                        reply += text
                        guard reply.utf8.count <= 65536 else { throw failure }
                    default: continue
                    }
                    continue
                }
                guard packet["id"] as? Int == id else { throw failure }
                if let error = packet["error"] as? Object { throw problem(error) }
                guard let result = packet["result"] as? Object else { throw failure }
                return result
            }
        }
        try checkHello(try call(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object()]))
        let created = try call(2, "session/new", ["cwd": cwd, "mcpServers": []])
        guard let sid = created["sessionId"] as? String, !sid.isEmpty else { throw failure }
        session = sid
        var settings = try Settings(created)
        // Only to list what there is may another Gemini model stand in for one that is gone.
        let wanted = requested ?? settings.current("model"), models = settings.models
        guard let selected = (models.first { $0.id == wanted } ?? (data == nil ? models.first : nil))?.id else {
            throw ProviderError.invalidConfig("Gemini model unavailable. Refresh models and choose again.")
        }
        for id in 3...4 {
            guard let (key, value) = try settings.nextChange(model: selected, thinking: thinking) else { continue }
            try settings.confirm(try call(id, "session/set_config_option", ["sessionId": sid, "configId": key, "value": value]), key, value)
        }
        let catalog = GeminiCatalog(models: models, levels: settings.choices("thought_level"), model: selected,
                                    thinking: settings.current("thought_level"))
        guard let data else { return Response(catalog: catalog, reply: "") }
        guard settings.isSet(model: selected, thinking: thinking) else { throw failure }
        let result = try call(5, "session/prompt", ["sessionId": sid, "prompt": try prompt(data)])
        guard result["stopReason"] as? String == "end_turn", !reply.isEmpty else { throw failure }
        return Response(catalog: catalog, reply: reply)
    }
}
