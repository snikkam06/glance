import Foundation
import Providers

/// Explicit diagnostic only. No desktop, microphone, API keys, retries or input actions.
enum SpeedProbe {
    static let requested = ProcessInfo.processInfo.arguments.contains("--test-plan-speeds")
    static let resultKey = "lastPlanSpeedCheck"

    static func run(models: [String], selected: String) async -> String {
        var pairs: [(String, ServiceSpeed)] = [(selected, .fast)]
        if let ultra = ServiceSpeed.ultraModels.first(where: models.contains) {
            if ultra != selected { pairs.append((ultra, .fast)) }
            pairs.append((ultra, .ultrafast))
        } else {
            pairs.append((selected, .ultrafast))
        }
        var results: [String] = []
        for (model, speed) in pairs {
            let value = await test(model, speed)
            results.append("\(model) · \(speed.label) → \(value)")
            UserDefaults.standard.set(results.joined(separator: "\n"), forKey: resultKey)
        }
        return results.joined(separator: "\n")
    }

    private static func test(_ model: String, _ speed: ServiceSpeed) async -> String {
        do {
            let socket = try ResponsesSocket(apiKey: PlanAccess.reference)
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                socket.close()
            }
            defer { timeout.cancel(); socket.close() }
            try await socket.opened()
            let body: [String: Any] = [
                "type": "response.create", "stream_id": "lane-1", "model": model, "store": false,
                "service_tier": speed.rawValue, "reasoning": ["effort": "low"],
                "instructions": "Reply with OK only.",
                "input": [["role": "user", "content": "Connection test."]]
            ]
            try await socket.send(String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))
            while true {
                let text = try await socket.receive()
                guard let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                let response = fields["response"] as? [String: Any]
                switch fields["type"] as? String {
                case "response.completed":
                    return ServiceSpeed.reported(response?["service_tier"] as? String)
                case "error", "response.failed", "response.incomplete":
                    let error = (fields["error"] ?? response?["error"]) as? [String: Any]
                    let code = error?["code"] as? String ?? "rejected"
                    return code.range(of: "^[a-z_]{1,64}$", options: .regularExpression) == nil ? "Rejected" : code
                default: continue
                }
            }
        } catch { return "Connection failed" }
    }
}
