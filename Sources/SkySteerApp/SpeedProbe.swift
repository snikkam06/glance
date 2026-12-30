import Foundation
import Providers
import LiveBrain

/// Explicit diagnostics only. No desktop, microphone, API keys or input actions.
enum SpeedProbe {
    /// Reuse the signed-in session without refreshing or writing it from a second process.
    private static func signIn() -> Bool {
        guard UserDefaults.standard.string(forKey: "billing") != "key",
              let saved = PlanStore.load(), let data = Data(base64Encoded: saved),
              let session = try? JSONDecoder().decode(PlanAuth.Session.self, from: data),
              session.expiry.timeIntervalSinceNow > 60 else { return false }
        PlanAccess.shared.replace(session.access, until: session.expiry)
        return true
    }

    /// Synthetic tasks with one provider, on the user's plan and with the model and level chosen in Settings.
    /// `--model`, `--effort` and `--speed` stand in for the settings, for this run only.
    static func compare(_ name: String, rounds: Int, scene: String? = nil, arguments: [String] = CommandLine.arguments) async -> String {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        guard let target = ProviderBenchmark.Target(rawValue: name) else {
            return "Use --benchmark-provider with one of: " + ProviderBenchmark.Target.allCases.map(\.rawValue).joined(separator: ", ")
        }
        guard target != .chatGPT else {
            guard signIn() else { return "Sign in to ChatGPT first." }
            defer { PlanAccess.shared.replace(nil) }
            let config = planConfig(model: value("--model"), effort: value("--effort"), speed: value("--speed"))
            return await ProviderBenchmark.run(target, options: LiveOptions(config: config), rounds: rounds, only: scene, recordings: value("--record"))
        }
        if target == .claudeAPI {
            guard let key = ClaudeKeyStore.load() else { return "Add an Anthropic API key first." }
            let settings = UserDefaults.standard
            let config = ProviderConfig(provider: .claudeAPI, model: value("--model") ?? settings.string(forKey: "claudeAPIModel") ?? ClaudeModel.haiku.id,
                                        apiKey: key, thinking: value("--effort") ?? settings.string(forKey: "claudeAPIEffort"))
            return await ProviderBenchmark.run(target, options: LiveOptions(config: config), rounds: rounds, only: scene, key: key, recordings: value("--record"))
        }
        if target == .claude {
            let settings = UserDefaults.standard
            guard let model = value("--model") ?? settings.string(forKey: "claudeModel"), !model.isEmpty else { return "Choose a Claude model first." }
            let config = ProviderConfig(provider: .claude, model: model,
                                        thinking: (value("--effort") ?? settings.string(forKey: "claudeEffort")).flatMap { $0.isEmpty ? nil : $0 })
            return await ProviderBenchmark.run(target, options: LiveOptions(config: config), rounds: rounds, only: scene, recordings: value("--record"))
        }
        guard let model = UserDefaults.standard.string(forKey: "geminiModel"), !model.isEmpty else { return "Choose a Gemini model first." }
        let config = ProviderConfig(provider: .antigravity, model: model, coordinates: .thousandths,
                                    thinking: UserDefaults.standard.string(forKey: "geminiThinking").flatMap { $0.isEmpty ? nil : $0 })
        return await ProviderBenchmark.run(target, options: LiveOptions(config: config), rounds: rounds, only: scene, recordings: value("--record"))
    }

    private static func planConfig(model: String? = nil, effort: String? = nil, speed: String? = nil) -> ProviderConfig {
        let settings = UserDefaults.standard
        let model = model ?? settings.string(forKey: "model") ?? OpenAIModel.terra.id
        let defaultEffort: ReasoningEffort = model == OpenAIModel.terra.id ? .noReasoning : .standard
        return ProviderConfig(model: model,
                                    apiKey: PlanAccess.reference,
                                    effort: (effort ?? settings.string(forKey: "effort")).flatMap(ReasoningEffort.init) ?? defaultEffort,
                                    speed: (speed ?? settings.string(forKey: "requestedSpeed")).flatMap(ServiceSpeed.init) ?? .fast)
    }

    static func checkSocket() async -> String {
        if CommandLine.arguments.contains("--check-hearing") {
            let status = await CodexEars().status()
            if status == .ready { return await HearingCheck.run(key: nil) }
            guard let key = HearingKeyStore.load() else { return "Codex: \(status.help ?? "")." }
            return await HearingCheck.run(key: key)
        }
        guard signIn() else { return "Sign in to ChatGPT first." }
        defer { PlanAccess.shared.replace(nil) }
        let config = planConfig()
        if CommandLine.arguments.contains("--benchmark-challenges") {
            let recovery = CommandLine.arguments.contains("--against-v2")
            return await PlanSocketCheck.benchmark(options: LiveOptions(config: config),
                                                   comparison: recovery ? .recovery : .challenges)
        }
        if CommandLine.arguments.contains("--benchmark-prompts") {
            return await PlanSocketCheck.benchmark(options: LiveOptions(config: config), comparison: .prompts)
        }
        if CommandLine.arguments.contains("--benchmark-plan") {
            return await PlanSocketCheck.benchmark(options: LiveOptions(config: config))
        }
        if CommandLine.arguments.contains("--check-plan-steering") {
            return await PlanSocketCheck.steering(options: LiveOptions(config: config))
        }
        return await PlanSocketCheck.run(options: LiveOptions(config: config))
    }

    static let priorityOnly = ProcessInfo.processInfo.arguments.contains("--test-plan-priority")
    static let requested = priorityOnly || ProcessInfo.processInfo.arguments.contains("--test-plan-speeds")
    static let resultKey = "lastPlanSpeedCheck"

    static func run(models: [String], selected: String) async -> String {
        var pairs: [(String, ServiceSpeed)] = [(selected, .standard), (selected, .fast)]
        if let ultra = ServiceSpeed.ultraModels.first(where: models.contains) {
            if ultra != selected { pairs.append((ultra, .fast)) }
            pairs.append((ultra, .ultrafast))
        } else {
            pairs.append((selected, .ultrafast))
        }
        if priorityOnly { pairs.removeAll { $0.1 != .fast } }
        let ws = await test(selected, .fast)
        var results = ["WebSocket · Fast → " + ws]
        for (model, speed) in pairs {
            let value = await http(model, speed)
            results.append("\(model) · \(speed.label) → \(value)")
            UserDefaults.standard.set(results.joined(separator: "\n"), forKey: resultKey)
        }
        return results.joined(separator: "\n")
    }

    private static func http(_ model: String, _ speed: ServiceSpeed) async -> String {
        do {
            let url = URL(string: "https://api.openai.com/v1/responses")!
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let token = try PlanAccess.shared.bearer(PlanAccess.reference, url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            var body: [String: Any] = [
                "model": model, "store": false, "stream": true,
                "reasoning": ["effort": "low"], "instructions": "Reply with OK only.",
                "input": [["role": "user", "content": "Connection test."]]
            ]
            if speed != .standard { body["service_tier"] = ProviderConfig(model: model, apiKey: PlanAccess.reference, speed: speed).wireTier }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (head, stream) = try await URLSessionTransport.shared.open(request)
            var data = Data()
            for try await chunk in stream {
                data.append(chunk)
                guard data.count < 524288 else { return "Oversize response" }
            }
            let text = String(decoding: data, as: UTF8.self)
            guard head.status == 200 else {
                return "HTTP \(head.status)" + (text.contains("service_tier") ? " (service_tier)" : "")
            }
            for line in text.split(separator: "\n") where line.hasPrefix("data:") {
                guard let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
                      event["type"] as? String == "response.completed",
                      let response = event["response"] as? [String: Any] else { continue }
                return ServiceSpeed.reported(response["service_tier"] as? String)
            }
            return "Incomplete"
        } catch { return "Connection failed" }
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
                "type": "response.create", "model": model, "store": false,
                "service_tier": ProviderConfig(model: model, apiKey: PlanAccess.reference, speed: speed).wireTier, "reasoning": ["effort": "low"],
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
                    let code = error?["code"] as? String ?? error?["type"] as? String ?? "rejected"
                    let detail = error?["message"] as? String ?? ""
                    for key in ["service_tier", "stream_id", "model", "instructions", "input", "stream", "WebSocket"] {
                        if detail.contains(key) { return "Rejected (" + key + ")" }
                    }
                    return code.range(of: "^[a-z_]{1,64}$", options: .regularExpression) == nil ? "Rejected" : code
                default: continue
                }
            }
        } catch { return "Connection failed" }
    }
}
