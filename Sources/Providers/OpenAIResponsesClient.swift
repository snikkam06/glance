import Foundation
import SkySteerCore

/// OpenAI Responses API with SSE streaming, used by Check Model. Tasks are sent by LiveBrain.
public struct OpenAIResponsesClient: ModelClient {
    /// Upper bound on streamed text per reply; anything larger is treated as a protocol error.
    static let maxOutputBytes = 256 * 1024

    private let config: ProviderConfig
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(config: ProviderConfig, transport: (any HTTPTransport)? = nil) throws {
        try config.validate()
        self.config = config
        apiKey = config.apiKey ?? ""
        self.transport = transport ?? URLSessionTransport.shared
    }

    private var tierKey: String { TierMemory.key(host: config.destinationHost, model: config.model, tier: config.speed.rawValue) }

    public func stream(_ request: TurnRequest) -> ModelStream {
        makeModelStream { [self] box in
            let body = try await self.open(request)
            var parser = SSEParser()
            var total = 0
            for try await chunk in body {
                for event in try parser.feed(chunk) {
                    guard let output = try Self.interpret(event.data) else { continue }
                    if case .delta(let text) = output {
                        total += text.utf8.count
                        guard total <= Self.maxOutputBytes else {
                            throw ProviderError.invalidResponse("The reply was too long.")
                        }
                        box.yield(output)
                        continue
                    }
                    box.yield(output)
                    return
                }
            }
            try Task.checkCancellation()
            throw ProviderError.streamEnded
        }
    }

    /// Opens the stream. If the server refuses `service_tier`, sends once more without it and remembers that
    /// for this host and model, so tasks skip it too.
    private func open(_ request: TurnRequest) async throws -> AsyncThrowingStream<Data, Error> {
        var payload = try body(request)
        let (head, stream) = try await transport.open(try urlRequest(payload))
        if head.status == 200 { return stream }
        let data = (try? await collectBody(stream, limit: 65_536)) ?? Data()
        guard head.status == 400, payload["service_tier"] != nil,
              String(decoding: data, as: UTF8.self).contains("service_tier") else {
            throw ProviderError.from(status: head.status, headers: head.headers, body: data)
        }
        TierMemory.markUnsupported(tierKey)
        payload["service_tier"] = nil
        return try await openChecked(transport, try urlRequest(payload))
    }

    private func urlRequest(_ payload: [String: Any]) throws -> URLRequest {
        guard let url = config.endpoint else {
            throw ProviderError.invalidConfig("The provider endpoint URL is not valid.")
        }
        var r = try jsonRequest(url, body: payload, timeout: config.provider.requestTimeout)
        if !apiKey.isEmpty { r.setValue("Bearer " + (try PlanAccess.shared.bearer(apiKey, url: url)), forHTTPHeaderField: "Authorization") }
        return r
    }

    /// Request shape: stream, no storage, low effort, fast tier,
    /// one screenshot at frame size with `detail: high`.
    func body(_ request: TurnRequest) throws -> [String: Any] {
        let image = try ImageEncoder.base64JPEG(request.observation.frame)
        var body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "store": false,
            "reasoning": ["effort": ReasoningEffort.standard.rawValue],
            "max_output_tokens": 4000,
            "instructions": Prompt.system,
            "input": [[
                "role": "user",
                "content": [
                    ["type": "input_text", "text": Prompt.userText(request)],
                    ["type": "input_image", "detail": "high", "image_url": "data:image/jpeg;base64," + image],
                ],
            ] as [String: Any]],
        ]
        if apiKey == PlanAccess.reference { body.removeValue(forKey: "max_output_tokens") }
        if !TierMemory.isUnsupported(tierKey) { body["service_tier"] = config.speed.rawValue }
        return body
    }

    private struct ServerEvent: Decodable {
        struct Failure: Decodable {
            let code: String?
            let type: String?
        }
        struct Response: Decodable {
            struct Incomplete: Decodable { let reason: String? }
            let service_tier: String?
            let incomplete_details: Incomplete?
            let error: Failure?
        }
        let type: String
        let delta: String?
        let response: Response?
        let error: Failure?
        let code: String?
    }

    /// Maps one SSE `data` payload. Returns nil for events that carry nothing for the session.
    static func interpret(_ data: String) throws -> ModelEvent? {
        if data == "[DONE]" { return nil }
        guard let event = try? JSONDecoder().decode(ServerEvent.self, from: Data(data.utf8)) else {
            throw ProviderError.invalidResponse("The stream contained an unreadable event.")
        }
        switch event.type {
        case "response.output_text.delta":
            return event.delta.flatMap { $0.isEmpty ? nil : ModelEvent.delta($0) }
        case "response.completed":
            ServiceSpeed.publish(event.response?.service_tier)
            return .completed
        case "response.incomplete":
            return .truncated(event.response?.incomplete_details?.reason ?? "incomplete")
        case "response.refusal.delta", "response.refusal.done":
            throw ProviderError.refused("the model declined the request")
        case "response.failed":
            throw failure(event.response?.error)
        case "error":
            throw failure(event.error ?? ServerEvent.Failure(code: event.code, type: nil))
        default:
            return nil
        }
    }

    private static func failure(_ f: ServerEvent.Failure?) -> ProviderError { failure(code: f?.code ?? f?.type) }

    /// Only the server's reason code is looked at, never its message.
    package static func failure(code: String?) -> ProviderError {
        let code = (code ?? "").lowercased()
        if code.contains("insufficient_quota") { return .quotaExceeded }
        if code.contains("rate_limit") { return .rateLimited(retryAfter: nil) }
        if code.contains("invalid_api_key") { return .unauthorized }
        if code.contains("server_error") || code.contains("overloaded") { return .server(status: 500) }
        if code.contains("image") { return .badRequest(status: 400) }
        return .invalidResponse("The provider reported a failure while answering.")
    }
}
