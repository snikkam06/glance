import Foundation

/// A channel to an agent that runs in a folder of its own. Replaceable in tests.
public protocol AgentChannel: ResponsesChannel {
    var folder: String { get }
}

/// The Antigravity CLI's documented ACP server, kept running and spoken to over its standard streams. One JSON object
/// per line each way. It signs in with the CLI's own cached Google account: no key is read, passed on or stored here.
///
/// The agent it runs has no tools and only `instructions` as its system prompt. Its folder is private, holds nothing
/// but that agent, and goes away with the process.
public final class AgentProcess: AgentChannel, @unchecked Sendable {
    public static let agentName = "glance"
    private static let maxLine = 4 << 20

    private let executable: String, root: URL, instructions: String
    private let process = Process(), input = Pipe(), output = Pipe()
    private let writing = DispatchQueue(label: "glance.agent.write", qos: .userInteractive)
    private let reading = DispatchQueue(label: "glance.agent.read", qos: .userInteractive)
    private let lines: AsyncThrowingStream<String, Error>, inbox: AsyncThrowingStream<String, Error>.Continuation
    /// Launching and stopping take turns, so a closed channel can never start a late process.
    private let lock = NSLock()
    private var closed = false

    public static func locate() throws -> String {
        let files = FileManager.default
        let paths = [files.homeDirectoryForCurrentUser.path + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        guard let path = paths.first(where: files.isExecutableFile(atPath:)) else {
            throw ProviderError.invalidConfig("Install Antigravity CLI and run agy acp --login with Google.")
        }
        return path
    }

    /// `executable` is another program only in tests.
    public init(instructions: String, executable: String? = nil) throws {
        self.executable = try executable ?? Self.locate()
        self.instructions = instructions
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("glance-agent-" + UUID().uuidString)
        (lines, inbox) = AsyncThrowingStream<String, Error>.makeStream()
    }

    deinit { close() }

    /// Where sessions run. Empty but for the agent.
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
            let files = FileManager.default, agents = root.appendingPathComponent(".agents/agents")
            try files.createDirectory(at: agents, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.definition(instructions).write(to: agents.appendingPathComponent(Self.agentName + ".md"), atomically: true, encoding: .utf8)
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["acp", "--agent", Self.agentName, "--sandbox", "--disable-telemetry", "--log-file", "/dev/null"]
            // Nothing of Glance's own environment, so no API key can turn this into billed access.
            process.environment = ["HOME": files.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "TMPDIR": files.temporaryDirectory.path, "LANG": "en_US.UTF-8"]
            process.currentDirectoryURL = root
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            // A write to a process that just died must fail, not end Glance.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        }
        reading.async { [output, inbox] in Self.read(output.fileHandleForReading, into: inbox) }
    }

    private static func read(_ handle: FileHandle, into inbox: AsyncThrowingStream<String, Error>.Continuation) {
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
