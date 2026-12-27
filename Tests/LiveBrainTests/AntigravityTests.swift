import XCTest
import Providers
@testable import LiveBrain

final class AntigravityTests: XCTestCase {
    typealias Object = Antigravity.Object

    func testDiscoveryAndUnconfirmedChangesNeverSendAPrompt() throws {
        let hello: Object = ["protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true]]]
        let model: Object = ["id": "model", "currentValue": "g", "options": [
            ["name": "Other", "value": "a"], ["name": "Gemini", "value": "g"]
        ]]
        let level: Object = ["id": "thought_level", "currentValue": "high",
                             "options": [["name": "Low", "value": "low"], ["name": "High", "value": "high"]]]
        let session: Object = ["sessionId": "s", "configOptions": [model, level]]
        func run(_ selected: String, _ thinking: String?, data: Data?) throws -> GeminiCatalog {
            var replies: [Object] = [["id": 1, "result": hello], ["id": 2, "result": session], ["id": 4, "result": session]]
            return try Antigravity.exchange(cwd: "/", data: data, model: selected, thinking: thinking, send: {
                XCTAssertNotEqual($0["method"] as? String, "session/prompt")
            }, receive: {
                guard !replies.isEmpty else { throw Antigravity.failure }
                return replies.removeFirst()
            }).catalog
        }
        let catalog = try run("g", nil, data: nil)
        XCTAssertEqual(catalog.models.map(\.id), ["g"])
        XCTAssertEqual(catalog.levels.map(\.id), ["low", "high"])
        XCTAssertEqual(catalog.thinking, "high")
        let body = try JSONSerialization.data(withJSONObject: ["messages": [
            ["content": [["image_url": ["url": "data:image/jpeg;base64,AA=="]]]]
        ]])
        XCTAssertThrowsError(try run("missing", "high", data: body))
        XCTAssertThrowsError(try run("g", "missing", data: body))
        XCTAssertThrowsError(try run("g", "low", data: body))
    }

    func testAntigravityExchange() throws {
        let model: Object = ["id": "model", "currentValue": "other", "options": [["name": "Gemini", "value": "g"]]]
        let start: [Object] = [
            ["id": 1, "result": ["protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true]]]],
            ["id": 2, "result": ["sessionId": "s", "configOptions": [model]]],
            ["id": 3, "result": ["configOptions": [
                ["id": "model", "currentValue": "g"],
                ["id": "thought_level", "currentValue": "high", "options": [["value": "low", "name": "Low"]]]
            ]]],
            ["id": 4, "result": ["configOptions": [
                ["id": "model", "currentValue": "g"], ["id": "thought_level", "currentValue": "low"]
            ]]]
        ]
        let body = try JSONSerialization.data(withJSONObject: ["messages": [
            ["content": [["image_url": ["url": "data:image/jpeg;base64," + Data([0]).base64EncodedString()]]]]
        ]])
        func update(_ kind: String) -> Object {
            ["method": "session/update", "params": ["sessionId": "s", "update": [
                "sessionUpdate": kind, "content": ["type": "text", "text": "x"]
            ]]]
        }
        func exchange(_ tail: [Object]) throws -> String {
            var packets = (start + tail).makeIterator()
            return try Antigravity.exchange(cwd: "/", data: body, model: "g", thinking: "low", send: { packet in
                if packet["id"] as? Int == 4 {
                    let params = packet["params"] as? Object
                    XCTAssertEqual(params?["configId"] as? String, "thought_level")
                    XCTAssertEqual(params?["value"] as? String, "low")
                }
                if packet["id"] as? Int == 5 {
                    let params = packet["params"] as? Object
                    XCTAssertEqual((params?["prompt"] as? [Object])?.first?["mimeType"] as? String, "image/jpeg")
                }
            }, receive: { try XCTUnwrap(packets.next()) }).reply
        }
        let chunk = update("agent_message_chunk")
        XCTAssertEqual(try exchange([update("agent_thought_chunk"), chunk, chunk,
                                     ["id": 5, "result": ["stopReason": "end_turn"]]]), "xx")
        XCTAssertThrowsError(try exchange([chunk, ["id": 5, "result": ["stopReason": "cancelled"]]]))
        XCTAssertThrowsError(try exchange([chunk, update("tool_call")]))
        XCTAssertThrowsError(try exchange([["method": "session/request_permission", "id": 9]]))
    }
}
