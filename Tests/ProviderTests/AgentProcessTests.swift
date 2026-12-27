import XCTest
@testable import Providers

/// A real child process, but never the real CLI: a shell script stands in for it.
final class AgentProcessTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func agent(_ script: String, instructions: String = "Only look.") throws -> AgentProcess {
        let path = folder.appendingPathComponent("agy").path
        try ("#!/bin/sh\n" + script + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        return try AgentProcess(instructions: instructions, executable: path)
    }

    private func ended(_ agent: AgentProcess) async -> Bool {
        for _ in 0..<200 where agent.isRunning || FileManager.default.fileExists(atPath: agent.folder) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return !agent.isRunning && !FileManager.default.fileExists(atPath: agent.folder)
    }

    func testOneProcessAnswersEveryLineAndEndsWithTheChannel() async throws {
        let agent = try agent("while read -r line; do echo \"$$ $line\"; done")
        try await agent.opened()
        try await agent.send("one")
        let first = try await agent.receive()
        let big = String(repeating: "x", count: 300_000)
        try await agent.send(big)
        let second = try await agent.receive()
        XCTAssertTrue(first.hasSuffix(" one"))
        XCTAssertTrue(second.hasSuffix(" " + big))
        XCTAssertEqual(first.split(separator: " ")[0], second.split(separator: " ")[0], "the same process")
        agent.close()
        let gone = await ended(agent)
        XCTAssertTrue(gone)
        do { try await agent.send("late"); XCTFail("sent") } catch {}
    }

    func testTheAgentHasNoToolsAndNoKeys() async throws {
        setenv("OPENAI_API_KEY", "not-a-key", 1)
        setenv("GEMINI_API_KEY", "not-a-key", 1)
        defer { unsetenv("OPENAI_API_KEY"); unsetenv("GEMINI_API_KEY") }
        let agent = try agent("echo \"$@\"; env | tr '\\n' ' '; echo; tr '\\n' ' ' < .agents/agents/glance.md; echo; read -r x")
        try await agent.opened()
        let arguments = try await agent.receive(), environment = try await agent.receive(), definition = try await agent.receive()
        XCTAssertEqual(arguments, "acp --agent glance --sandbox --disable-telemetry --log-file /dev/null")
        XCTAssertFalse(environment.contains("API_KEY"), environment)
        XCTAssertTrue(definition.contains("tools: []") && definition.contains("excludeDefaultComponents: true")
                      && definition.contains("commandExecutionPolicy: \"off\"") && definition.contains("Only look."), definition)
        agent.close()
        let gone = await ended(agent)
        XCTAssertTrue(gone)
    }

    func testClaudeRunsWithoutToolsSettingsHistoryOrKeys() async throws {
        let keys = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK"]
        keys.forEach { setenv($0, "not-a-key", 1) }
        defer { keys.forEach { unsetenv($0) } }
        let path = folder.appendingPathComponent("claude").path
        try "#!/bin/sh\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done; echo; env | tr '\\n' ' '; echo; ls -A | wc -l; read -r x\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        let agent = try AgentProcess(.claude(model: "sonnet", effort: "low", instructions: "Only look."), executable: path)
        try await agent.opened()
        let arguments = try await agent.receive(), environment = try await agent.receive(), files = try await agent.receive()
        for part in ["[-p]", "[--tools][]", "[--strict-mcp-config]", "[--setting-sources][]", "[--disable-slash-commands]", "[--no-session-persistence]",
                     "[--model][sonnet]", "[--effort][low]", "[--system-prompt][Only look.]"] {
            XCTAssertTrue(arguments.contains(part), "\(part) in \(arguments)")
        }
        XCTAssertFalse(environment.contains("not-a-key"), environment)
        XCTAssertTrue(environment.contains("USER=\(NSUserName())"), "the CLI cannot find its sign-in without it")
        XCTAssertEqual(files.trimmingCharacters(in: .whitespaces), "0")
        agent.close()
        let gone = await ended(agent)
        XCTAssertTrue(gone)
    }

    func testAProcessThatIgnoresTheEndOfItsInputIsKilled() async throws {
        let agent = try agent("trap '' TERM HUP; echo up; while :; do sleep 0.05; done")
        try await agent.opened()
        _ = try await agent.receive()
        agent.close()
        let gone = await ended(agent)
        XCTAssertTrue(gone)
    }

    func testAnEndedProcessIsReported() async throws {
        let agent = try agent("echo bye")
        try await agent.opened()
        let last = try await agent.receive()
        XCTAssertEqual(last, "bye")
        do { _ = try await agent.receive(); XCTFail("received") } catch { XCTAssertEqual(error as? ProviderError, .streamEnded) }
        agent.close()
    }

    func testAClosedChannelNeverStartsAProcess() async throws {
        let agent = try agent("echo late")
        agent.close()
        do { try await agent.opened(); XCTFail("started") } catch {}
        XCTAssertFalse(agent.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: agent.folder))
    }
}
