import Foundation
import Providers

/// Claude over Anthropic's Messages API with the user's own API key. Every request is complete in itself and billed to
/// that key. It shares nothing with `ClaudeCode`, so neither way of paying can turn into the other.
enum ClaudeAPI {
    typealias Object = [String: Any]
    static let version = "2026-10-21"
    /// Thinking counts too. A command reply is far shorter, so this only ends one that runs away.
    static let maxTokens = 16_000

    static func request(options: LiveOptions, key: String, instructions: String, messages: [Object]) throws -> URLRequest {
        // The ChatGPT sign-in is never a key for Anthropic.
        guard !key.isEmpty, key != PlanAccess.reference else { throw ProviderError.missingKey }
        guard options.provider == .claudeAPI, let url = options.provider.endpoint else {
            throw ProviderError.invalidConfig("The Claude API address is not valid.")
        }
        var body: Object = [
            "model": options.model, "max_tokens": maxTokens, "stream": true, "messages": messages,
            // The instructions are the same in every request, so only the first one pays for them in full.
            "system": [["type": "text", "text": instructions, "cache_control": ["type": "ephemeral"]] as Object],
        ]
        if options.thinking == ClaudeModel.noThinking {
            // Anthropic takes this only at `high` effort or below.
            body["thinking"] = ["type": "disabled"]
            body["output_config"] = ["effort": "low"]
        } else if let effort = options.thinking { body["output_config"] = ["effort": effort] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: options.provider.requestTimeout)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        return request
    }

    /// Streams one reply and hands over each complete line as soon as its newline arrives. The last line is handed over
    /// only when the reply ended normally, so a command that was cut off never runs.
    @discardableResult
    static func read(_ request: URLRequest, log: LiveRunLog?, isChained: Bool = false, session: URLSession = LiveAPI.session,
                     onFirst: () -> Void, onLine: (String) -> Void) async throws -> [Object] {
        var sent: Object = ["transport": "http", "chained": isChained, "body_bytes": request.httpBody?.count ?? 0]
        if let host = request.url?.host { sent["host"] = host }
        log?.write("request_sent", sent)
        let (bytes, response) = try await LiveAPI.stream(request, session: session)
        let http = response as? HTTPURLResponse, status = http?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 65_536 { break }
                }
            } catch {} // the status alone says enough
            try Task.checkCancellation()
            throw failure(status: status, retryAfter: http?.value(forHTTPHeaderField: "retry-after"), body: body)
        }
        var reply = Reply()
        for try await line in bytes.lines where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? Object else { continue }
            if try reply.take(event, log: log, onFirst: onFirst, onLine: onLine) { return reply.content }
        }
        throw ProviderError.streamEnded
    }

    /// Follows the events of one reply.
    struct Reply {
        private var assembler = LiveLineAssembler()
        private var hasOutput = false, hasThought = false, stop: String?
        private var tokens: Object = [:]
        /// What Claude wrote, block for block and with its signed thinking, as the conversation has to repeat it.
        private(set) var content: [Object] = []

        private mutating func add(_ delta: Object) {
            guard !content.isEmpty else { return }
            let last = content.count - 1
            for (field, key) in [("text", "text"), ("thinking", "thinking"), ("signature", "signature")] {
                guard let more = delta[field] as? String else { continue }
                content[last][key] = (content[last][key] as? String ?? "") + more
            }
        }

        /// True when the reply is complete. Throws when it failed, was declined or was cut off.
        mutating func take(_ event: Object, log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) throws -> Bool {
            switch event["type"] as? String {
            case "message_start":
                log?.write("request_accepted")
                let usage = (event["message"] as? Object)?["usage"] as? Object
                let read = usage?["cache_read_input_tokens"] as? Int ?? 0
                // Anthropic counts what came from or went into the cache apart from the rest of the input.
                tokens["input_tokens"] = (usage?["input_tokens"] as? Int ?? 0) + read + (usage?["cache_creation_input_tokens"] as? Int ?? 0)
                tokens["cached_tokens"] = read
            case "content_block_start":
                if let block = event["content_block"] as? Object { content.append(block) }
                // A next block means the one before it is whole. Its last line must not run into the new text.
                if (event["content_block"] as? Object)?["type"] as? String == "text" { assembler.flush().forEach(onLine) }
            case "content_block_delta":
                guard let delta = event["delta"] as? Object else { break }
                add(delta)
                if !hasThought, !hasOutput, ["thinking_delta", "signature_delta"].contains(delta["type"] as? String) {
                    log?.write("first_thought")
                    hasThought = true
                }
                guard delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String, !text.isEmpty else { break }
                if !hasOutput {
                    log?.write("first_output")
                    onFirst()
                    hasOutput = true
                }
                assembler.push(text).forEach(onLine)
            case "message_delta":
                stop = (event["delta"] as? Object)?["stop_reason"] as? String ?? stop
                let usage = event["usage"] as? Object
                tokens["output_tokens"] = usage?["output_tokens"] as? Int ?? tokens["output_tokens"]
                tokens["thought_tokens"] = (usage?["output_tokens_details"] as? Object)?["thinking_tokens"] as? Int ?? tokens["thought_tokens"]
            case "message_stop":
                switch stop {
                case "end_turn", "stop_sequence": break
                case "refusal": throw ProviderError.refused("Claude declined this request")
                case "max_tokens", "model_context_window_exceeded": throw ProviderError.invalidResponse("The reply was cut off.")
                default: throw ProviderError.invalidResponse("Claude ended the reply in an unexpected way.")
                }
                assembler.flush().forEach(onLine)
                log?.write("response_done", tokens)
                return true
            case "error":
                throw failure(type: (event["error"] as? Object)?["type"] as? String)
            default: break // Pings, thinking and whatever is added later.
            }
            return false
        }
    }

    /// Only the fixed codes of an answer are looked at. Its text never gets past here.
    static func failure(status: Int, retryAfter: String?, body: Data) -> ProviderError {
        let error = ((try? JSONSerialization.jsonObject(with: body)) as? Object)?["error"] as? Object
        let code = (error?["details"] as? Object)?["error_code"] as? String
        if status == 402 || code == "enforced_spend_limit_reached" { return .quotaExceeded }
        // An account without credit or access is turned away with the same status as a malformed request.
        if status == 400 { return .invalidConfig("Anthropic did not accept the request (400). Check the credit and model access of your account in the Claude Console.") }
        return .from(status: status, headers: retryAfter.map { ["retry-after": $0] } ?? [:], body: Data())
    }

    /// An error in the middle of a reply has a type but no status.
    static func failure(type: String?) -> ProviderError {
        switch type {
        case "authentication_error": return .unauthorized
        case "permission_error": return .forbidden
        case "not_found_error": return .modelNotFound
        case "billing_error": return .quotaExceeded
        case "rate_limit_error": return .rateLimited(retryAfter: nil)
        case "invalid_request_error": return .badRequest(status: 400)
        case "request_too_large": return .badRequest(status: 413)
        case "timeout_error": return .timeout
        case "overloaded_error": return .server(status: 529)
        case "api_error": return .server(status: 500)
        default: return .streamEnded
        }
    }
}
