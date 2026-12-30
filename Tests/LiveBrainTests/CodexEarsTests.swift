import Foundation
import Providers
import XCTest
@testable import LiveBrain

/// Codex's app server in memory, with the messages version 0.178.0 was seen to send. No process, network or account.
private final class FakeCodex: AgentChannel, @unchecked Sendable {
    typealias Object = [String: Any]
    let folder = "/tmp/codex"
    var account: Object? = ["type": "chatgpt"]
    var modalities = ["text", "image", "audio"]
    var thread: Object = ["model": "gpt-6.3-astra", "modelProvider": "openai", "approvalPolicy": "never",
                          "sandbox": ["type": "readOnly", "networkAccess": false], "thread": ["id": "t"]]
    /// What follows the question.
    var turn: [Object] = FakeCodex.say("A bell.")
    private let lock = NSLock()
    private var calls: [(method: String, params: Object)] = [], ended = false
    private let stream: AsyncThrowingStream<String, Error>, input: AsyncThrowingStream<String, Error>.Continuation

    init() { (stream, input) = AsyncThrowingStream<String, Error>.makeStream() }

    static func item(_ type: String, _ text: String = "") -> Object {
        ["method": "item/completed", "params": ["item": ["type": type, "text": text]]]
    }
    static func end(_ status: String = "completed", _ error: Any = NSNull()) -> Object {
        ["method": "turn/completed", "params": ["turn": ["status": status, "error": error]]]
    }
    static func say(_ text: String) -> [Object] {
        [item("userMessage"), item("agentMessage", "Listening."), item("agentMessage", text), end()]
    }

    func params(_ method: String) -> Object? { lock.withLock { calls.first { $0.method == method }?.params } }
    var isClosed: Bool { lock.withLock { ended } }

    func opened() async throws {}
    func send(_ text: String) async throws {
        let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object, method = message["method"] as! String
        lock.withLock { calls.append((method, message["params"] as? Object ?? [:])) }
        guard let id = message["id"] else { return }
        let result: Object
        switch method {
        case "account/read": result = ["account": account ?? NSNull()]
        case "model/list": result = ["data": [["model": "gpt-6.1-terra", "inputModalities": ["text"]],
                                              ["model": "gpt-6.3-astra", "inputModalities": modalities]]]
        case "config/read": result = ["config": ["sandbox_mode": "danger-full-access", "mcp_servers": ["mail": ["command": "x"], "a.b": [:] as Object]]]
        case "thread/start": result = thread
        default: result = [:]
        }
        push(["id": id, "result": result])
        if method == "turn/start" { turn.forEach(push) }
    }
    private func push(_ object: Object) { input.yield(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
    func receive() async throws -> String {
        for try await text in stream { return text }
        throw ProviderError.streamEnded
    }
    func close() {
        lock.withLock { ended = true }
        input.finish(throwing: ProviderError.streamEnded)
    }
}

final class CodexEarsTests: XCTestCase {
    private func ears(_ codex: FakeCodex, patience: Double = 5) -> CodexEars {
        var ears = CodexEars { codex }
        ears.patience = patience
        return ears
    }

    private func ask(_ codex: FakeCodex, patience: Double = 5) async throws -> String {
        let hearing = Hearing(codex: ears(codex, patience: patience), sound: SoundBuffer(), sharesTaskKey: false)
        return try await hearing.ask("What rings?", clip: SoundClip(samples: [1, 2], rate: 16_000),
                                     looks: [.init(at: 61_000, dataURL: "data:image/jpeg;base64,AA==")], task: LiveOptions(), log: nil)
    }

    func testAstraGetsTheClipAndItsLastWordsAreTheAnswer() async throws {
        let codex = FakeCodex()
        let answer = try await ask(codex)
        XCTAssertEqual(answer, "A bell.")
        XCTAssertTrue(codex.isClosed, "nothing keeps running")
        let turn = try XCTUnwrap(codex.params("turn/start")), input = try XCTUnwrap(turn["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["audio", "text", "image", "text"])
        XCTAssertTrue((input[0]["url"] as? String ?? "").hasPrefix("data:audio/wav;base64,"), "sound is never a file")
        XCTAssertEqual(input[1]["text"] as? String, "Screen at 1:01:")
        XCTAssertEqual(turn["effort"] as? String, "low")
    }

    func testCodexCanOnlyAnswer() async throws {
        let codex = FakeCodex()
        _ = try await ask(codex)
        let thread = try XCTUnwrap(codex.params("thread/start"))
        XCTAssertEqual(thread["model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual(thread["modelProvider"] as? String, "openai")
        XCTAssertEqual([thread["approvalPolicy"] as? String, thread["sandbox"] as? String], ["never", "read-only"])
        XCTAssertEqual(thread["ephemeral"] as? Bool, true)
        XCTAssertEqual((thread["environments"] as? [Any])?.count, 0)
        XCTAssertEqual(thread["baseInstructions"] as? String, Hearing.instructions)
        let config = try XCTUnwrap(thread["config"] as? [String: Any])
        XCTAssertEqual(config["mcp_servers"] as? [String: [String: Bool]], ["mail": ["enabled": false], "a.b": ["enabled": false]])
        let features = try XCTUnwrap(config["features"] as? [String: Bool])
        XCTAssertFalse(features.values.contains(true))
        for name in ["shell_tool", "unified_exec", "plugins", "apps", "hooks", "multi_agent_v2", "computer_use"] {
            XCTAssertEqual(features[name], false, name)
        }
    }

    func testAnythingButAnAnswerEndsIt() async {
        for message in [FakeCodex.item("commandExecution"), FakeCodex.item("mcpToolCall"), FakeCodex.item("fileChange"),
                        ["id": 9, "method": "item/commandExecution/requestApproval", "params": [:] as [String: Any]],
                        ["method": "mcpServer/startupStatus/updated", "params": ["name": "mail"]]] {
            let codex = FakeCodex()
            codex.turn = [message] + FakeCodex.say("SECRET")
            await assertFails(codex, "invalid_response")
            XCTAssertTrue(codex.isClosed)
        }
    }

    func testNothingIsSentToAThreadWithMoreRights() async {
        for (key, value) in [("sandbox", ["type": "dangerFullAccess"] as Any), ("approvalPolicy", "on-request"),
                             ("model", "gpt-6.1-terra"), ("modelProvider", "other")] {
            let codex = FakeCodex()
            codex.thread[key] = value
            await assertFails(codex, "invalid_response")
            XCTAssertNil(codex.params("turn/start"), key)
        }
    }

    func testItNeverRunsOnAnAPIKey() async {
        for account in [["type": "apiKey"], nil] as [[String: Any]?] {
            let codex = FakeCodex()
            codex.account = account
            let status = await ears(codex).status()
            XCTAssertEqual(status, .signedOut)
            let another = FakeCodex()
            another.account = account
            await assertFails(another, "invalid_config")
            XCTAssertNil(another.params("thread/start"))
        }
    }

    func testTheStatusSaysWhatIsMissing() async {
        let codex = FakeCodex()
        var status = await ears(codex).status()
        XCTAssertEqual(status, .ready)
        XCTAssertNil(codex.params("thread/start"), "looking asks no model")
        let old = FakeCodex()
        old.modalities = ["text", "image"]
        status = await ears(old).status()
        XCTAssertEqual(status, .outdated)
        status = await CodexEars { throw ProviderError.invalidConfig("Install") }.status()
        XCTAssertEqual(status, .missing)
        for status in [CodexEars.Status.missing, .signedOut, .outdated, .failed] { XCTAssertNotNil(status.help) }
    }

    func testFailuresAreToldInFixedWords() async {
        for (info, code) in [("usageLimitExceeded" as Any, "invalid_config"), ("serverOverloaded", "server_error"), ("other", "invalid_response"),
                             (["httpConnectionFailed": ["httpStatusCode": 502]], "network")] {
            let codex = FakeCodex()
            codex.turn = [FakeCodex.end("failed", ["message": "SECRET", "codexErrorInfo": info])]
            await assertFails(codex, code)
        }
        let silent = FakeCodex()
        silent.turn = []
        await assertFails(silent, "timeout", patience: 0.1)
        XCTAssertTrue(silent.isClosed)
    }

    func testStopEndsCodex() async {
        let codex = FakeCodex()
        codex.turn = []
        let task = Task { try await self.ask(codex) }
        for _ in 0..<200 where codex.params("turn/start") == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertTrue(codex.isClosed)
    }

    private func assertFails(_ codex: FakeCodex, _ code: String, patience: Double = 5, line: UInt = #line) async {
        do {
            let answer = try await ask(codex, patience: patience)
            XCTFail("answered \(answer)", line: line)
        } catch {
            XCTAssertEqual(ProviderError.from(error).code, code, line: line)
            XCTAssertFalse(ProviderError.from(error).hint.contains("SECRET"), line: line)
        }
    }
}
