import XCTest
import Providers
@testable import LiveBrain

final class AntigravityTests: XCTestCase {
    typealias Object = Antigravity.Object

    func testAntigravityExchange() throws {
        let model: Object = ["id": "model", "currentValue": "other", "options": [["name": "Gemini", "value": "g"]]]
        let start: [Object] = [
            ["id": 1, "result": ["protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true]]]],
            ["id": 2, "result": ["sessionId": "s", "configOptions": [model]]],
            ["id": 3, "result": ["configOptions": [["id": "model", "currentValue": "g"]]]]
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
            return try Antigravity.exchange(cwd: "/", data: body, send: { packet in
                if packet["id"] as? Int == 4 {
                    let params = packet["params"] as? Object
                    XCTAssertEqual((params?["prompt"] as? [Object])?.first?["mimeType"] as? String, "image/jpeg")
                }
            }, receive: { try XCTUnwrap(packets.next()) })
        }
        let chunk = update("agent_message_chunk")
        XCTAssertEqual(try exchange([update("agent_thought_chunk"), chunk, chunk,
                                     ["id": 4, "result": ["stopReason": "end_turn"]]]), "xx")
        XCTAssertThrowsError(try exchange([chunk, ["id": 4, "result": ["stopReason": "cancelled"]]]))
        XCTAssertThrowsError(try exchange([chunk, update("tool_call")]))
        XCTAssertThrowsError(try exchange([["method": "session/request_permission", "id": 9]]))
    }
}
