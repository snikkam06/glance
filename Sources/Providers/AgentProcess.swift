import Foundation

/// A channel to an agent that runs in a folder of its own. Replaceable in tests.
public protocol AgentChannel: ResponsesChannel {
    var folder: String { get }
}

/// How to start an agent CLI the user has installed: without tools, and with only Glance's instructions as system prompt.
public struct AgentProgram: Sendable {
    let locate: @Sendable () throws -> String
    let arguments: [String]
    var environment: [String: String] = [:]
    /// Written to the private folder before the start, by relative path.
    var files: [String: String] = [:]
    /// The longest line it may write.
    var maxLine = 4 << 20

    static func find(_ name: String, orElse help: String) throws -> String {
        let files = FileManager.default
        let folders = [files.homeDirectoryForCurrentUser.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        guard let path = folders.map({ $0 + "/" + name }).first(where: files.isExecutableFile(atPath:)) else {
            throw ProviderError.invalidConfig(help)
        }
        return path
    }

    /// The Antigravity CLI's documented ACP server.
    static func antigravity(instructions: String) -> AgentProgram {
        AgentProgram(locate: AgentProcess.locate,
                     arguments: ["acp", "--agent", AgentProcess.agentName, "--sandbox", "--disable-telemetry", "--log-file", "/dev/null"],
                     files: [".agents/agents/\(AgentProcess.agentName).md": AgentProcess.definition(instructions)])
    }

    /// The Codex CLI's app server. `CodexEars` turns off what an agent could do; this keeps the user's own additions out.
    public static func codex() -> AgentProgram {
        AgentProgram(locate: { try find("codex", orElse: "Install Codex CLI and run codex login.") },
                     arguments: ["app-server", "-c", "notify=[]", "-c", "history.persistence=\"none\"", "-c", "analytics.enabled=false"],
                     // Its log is a file.
                     environment: ["RUST_LOG": "off"],
                     // It repeats what it was sent, which can be minutes of sound and many pictures.
                     maxLine: 64 << 20)
    }

    /// The Claude Code CLI in its documented streaming mode. It loads none of the user's settings, hooks, plugins, memory
    /// or MCP servers, and saves no conversation. A model or effort left out is only for reading what there is.
    public static func claude(model: String? = nil, effort: String? = nil, instructions: String) -> AgentProgram {
        AgentProgram(locate: { try find("claude", orElse: "Install Claude Code and sign in with claude auth login.") },
                     arguments: ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                                 "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands", "--no-session-persistence"]
                        + (model.map { ["--model", $0] } ?? []) + (effort.map { ["--effort", $0 == ClaudeModel.noThinking ? "low" : $0] } ?? []) + ["--system-prompt", instructions],
                     // It finds its sign-in in the Keychain by the user's name.
                     environment: ["USER": NSUserName(), "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]
                        // Documented to turn thinking off for the models that allow it.
                        .merging(effort == ClaudeModel.noThinking ? ["MAX_THINKING_TOKENS": "0"] : [:]) { $1 })
    }
}

/// An agent CLI, kept running and spoken to over its standard streams. One JSON object per line each way. It signs in
/// by itself with the account the user gave it: no key or token is read, passed on or stored here.
///
/// Its folder is private, holds nothing but what the program needs, and goes away with the process.
public final class AgentProcess: AgentChannel, @unchecked Sendable {
    public static let agentName = "glance"

    private let executable: String, root: URL, program: AgentProgram
    private let process = Process(), input = Pipe(), output = Pipe()
    private let writing = DispatchQueue(label: "glance.agent.write", qos: .userInteractive)
    private let reading = DispatchQueue(label: "glance.agent.read", qos: .userInteractive)
    private let lines: AsyncThrowingStream<String, Error>, inbox: AsyncThrowingStream<String, Error>.Continuation
    /// Launching and stopping take turns, so a closed channel can never start a late process.
    private let lock = NSLock()
    private var closed = false

    public static func locate() throws -> String {
        try AgentProgram.find("agy", orElse: "Install Antigravity CLI and run agy acp --login with Google.")
    }

    /// `executable` is another program only in tests.
    public init(_ program: AgentProgram, executable: String? = nil) throws {
        self.executable = try executable ?? program.locate()
        self.program = program
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("glance-agent-" + UUID().uuidString)
        (lines, inbox) = AsyncThrowingStream<String, Error>.makeStream()
    }

    public convenience init(instructions: String, executable: String? = nil) throws {
        try self.init(.antigravity(instructions: instructions), executable: executable)
    }

    /// The process a provider's requests go through.
    public convenience init(provider: ModelProvider, model: String, thinking: String?, instructions: String) throws {
        try self.init(provider == .claude ? .claude(model: model, effort: thinking, instructions: instructions)
                      : .antigravity(instructions: instructions))
    }

    deinit { close() }

    /// Where sessions run. Empty but for the program's own files.
    public var folder: String { root.path }

    static func definition(_ instructions: String) -> String {
        """
        ---
        name: \(agentName)
        description: Return Glance screen commands as plain text
        tools: []
        excludeDefaultComponents: true
        commandExecutionPolicy: "off"
        ---
        \(instructions)
        """
    }

    /// Starts the process. Its first answer, not this, shows that it works.
    public func opened() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            writing.async { done.resume(with: Result { try self.launch() }) }
        }
    }

    private func launch() throws {
        try lock.withLock {
            guard !closed else { throw CancellationError() }
            let files = FileManager.default
            try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for (path, text) in program.files {
                let file = root.appendingPathComponent(path)
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = program.arguments
            // Nothing of Glance's own environment, so no API key can turn this into billed access.
            process.environment = ["HOME": files.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "TMPDIR": files.temporaryDirectory.path, "LANG": "en_US.UTF-8"].merging(program.environment) { $1 }
            process.currentDirectoryURL = root
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            // A write to a process that just died must fail, not end Glance.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        }
        reading.async { [output, inbox, program] in Self.read(output.fileHandleForReading, into: inbox, maxLine: program.maxLine) }
    }

    private static func read(_ handle: FileHandle, into inbox: AsyncThrowingStream<String, Error>.Continuation, maxLine: Int) {
        let descriptor = handle.fileDescriptor
        var pending = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Foundation.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            var rest = chunk[0..<count]
            while let end = rest.firstIndex(of: 10) {
                pending.append(contentsOf: rest[..<end])
                inbox.yield(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
                rest = rest[(end + 1)...]
            }
            pending.append(contentsOf: rest)
            guard pending.count < maxLine else { break }
        }
        inbox.finish(throwing: ProviderError.streamEnded)
    }

    public func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            writing.async { [self] in
                done.resume(with: Result {
                    guard !lock.withLock({ closed }) else { throw ProviderError.streamEnded }
                    try input.fileHandleForWriting.write(contentsOf: Data((text + "\n").utf8))
                })
            }
        }
    }

    public func receive() async throws -> String {
        for try await line in lines { return line }
        throw ProviderError.streamEnded
    }

    /// Ends the input, on which the CLI exits by itself, and makes sure of it shortly after.
    public func close() {
        let launched = lock.withLock { () -> Bool? in
            guard !closed else { return nil }
            closed = true
            return process.isRunning
        }
        guard let launched else { return }
        inbox.finish(throwing: ProviderError.streamEnded)
        let process = process, input = input, root = root
        // Now, as Glance itself may be about to quit. Once more below, in case the process still wrote something.
        try? FileManager.default.removeItem(at: root)
        if launched {
            // A write that is stuck on a full pipe must not keep the process alive.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                try? FileManager.default.removeItem(at: root)
            }
        }
        writing.async { try? input.fileHandleForWriting.close() }
    }

    /// For tests: whether the process is still there.
    var isRunning: Bool { process.isRunning }
}
