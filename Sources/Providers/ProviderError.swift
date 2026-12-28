import Foundation
import SkySteerCore

/// Every failure a provider can report. Messages are short English sentences that never contain
/// the API key, the user's text, or raw server error bodies.
public enum ProviderError: Error, Equatable, Sendable {
    case missingKey
    case invalidConfig(String)
    /// 401.
    case unauthorized
    /// 403: the key is valid but may not use this model or endpoint.
    case forbidden
    case modelNotFound
    case badRequest(status: Int)
    /// 429 for request or token rate.
    case rateLimited(retryAfter: TimeInterval?)
    /// 429 because the account is out of credit or quota.
    case quotaExceeded
    /// 5xx.
    case server(status: Int)
    case httpStatus(Int)
    case redirectRefused
    case timeout
    case cancelled
    case network
    /// A local model server could not be reached at the configured loopback address.
    case unreachable(String)
    /// The stream closed before a terminal event.
    case streamEnded
    case invalidResponse(String)
    /// The model declined, a safety filter fired, or there was nothing usable to execute.
    case refused(String)
    case imageEncoding
    case visionCheckFailed(String)

    /// Short code for logs and HUD; never includes user data.
    public var code: String {
        switch self {
        case .missingKey: return "missing_key"
        case .invalidConfig: return "invalid_config"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .modelNotFound: return "model_not_found"
        case .badRequest: return "bad_request"
        case .rateLimited: return "rate_limited"
        case .quotaExceeded: return "quota_exceeded"
        case .server: return "server_error"
        case .httpStatus: return "http_status"
        case .redirectRefused: return "redirect_refused"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .network: return "network"
        case .unreachable: return "unreachable"
        case .streamEnded: return "stream_ended"
        case .invalidResponse: return "invalid_response"
        case .refused: return "refused"
        case .imageEncoding: return "image_encoding"
        case .visionCheckFailed: return "vision_check_failed"
        }
    }

    /// Converts any thrown error into a `ProviderError` without inspecting user content.
    public static func from(_ error: Error, cancelled: Bool = false, localAddress: String? = nil) -> ProviderError {
        if cancelled { return .cancelled }
        if let e = error as? ProviderError { return e }
        if error is CancellationError { return .cancelled }
        if let e = error as? URLError {
            switch e.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .userAuthenticationRequired: return .unauthorized
            case .httpTooManyRedirects, .redirectToNonExistentLocation: return .redirectRefused
            case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData:
                return .invalidResponse("The server sent a response that could not be read.")
            case .networkConnectionLost: return .streamEnded
            default:
                if let localAddress, !localAddress.isEmpty { return .unreachable(localAddress) }
                return .network
            }
        }
        if let localAddress, !localAddress.isEmpty { return .unreachable(localAddress) }
        return .network
    }

    /// Maps a non-success HTTP status. The body is only searched for well-known reason codes
    /// and is never copied into the error.
    package static func from(status: Int, headers: [String: String], body: Data) -> ProviderError {
        let text = String(decoding: body.prefix(65_536), as: UTF8.self)
        switch status {
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .modelNotFound
        case 408: return .timeout
        case 429:
            if text.contains("insufficient_quota") { return .quotaExceeded }
            return .rateLimited(retryAfter: headers["retry-after"].flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) })
        case 300..<400: return .redirectRefused
        case 400..<500: return .badRequest(status: status)
        case 500..<600: return .server(status: status)
        default: return .httpStatus(status)
        }
    }
}

extension ProviderError {
    /// What happened and what to do, for the capsule. Fixed text, like `errorDescription`.
    public var hint: String {
        let next: String
        switch self {
        case .unauthorized: next = "Check the key in Settings."
        case .forbidden, .modelNotFound: next = "Check the model in Settings."
        case .quotaExceeded: next = "Check billing with the provider."
        case .rateLimited(nil), .server, .timeout: next = "Wait a moment, then try again."
        case .network, .streamEnded: next = "Check your connection, then try again."
        case .unreachable: next = "Make sure the local model server is running, then try again."
        default: next = ""
        }
        return [errorDescription ?? "The model request failed.", next].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension ProviderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingKey: return "No API key is set."
        case .invalidConfig(let why): return why
        case .unauthorized: return "The provider rejected the API key (401)."
        case .forbidden: return "The API key is not allowed to use this model or endpoint (403)."
        case .modelNotFound: return "The model was not found, or this account cannot use it (404)."
        case .badRequest(let status): return "The provider did not accept the request (\(status)). Check the model name and whether it accepts images."
        case .rateLimited(let after):
            if let after { return "The provider is rate limiting requests (429). Try again in \(Int(after.rounded(.up))) s." }
            return "The provider is rate limiting requests (429)."
        case .quotaExceeded: return "The account has run out of quota or credit (429)."
        case .server(let status): return "The provider had a server error (\(status))."
        case .httpStatus(let status): return "The provider answered with an unexpected status (\(status))."
        case .redirectRefused: return "The provider tried to redirect the request; redirects are refused."
        case .timeout: return "The request timed out."
        case .cancelled: return "The request was cancelled."
        case .network: return "The provider could not be reached."
        case .unreachable(let address): return "The local model server is not reachable at \(address)."
        case .streamEnded: return "The response stream ended early."
        case .invalidResponse(let why): return why
        case .refused(let why): return "The model gave no usable command: \(why)."
        case .imageEncoding: return "The screenshot could not be encoded."
        case .visionCheckFailed(let why): return "The vision check failed: \(why)."
        }
    }
}
