import Foundation

/// Sessions keep a reference while the OAuth credential rotates in memory.
public final class PlanAccess: @unchecked Sendable {
    public static let shared = PlanAccess()
    public static let reference = "chatgpt:" + UUID().uuidString
    private let lock = NSLock()
    private var current: (String, Date)?
    public func replace(_ token: String?, until: Date = .distantPast) {
        lock.withLock { current = token.map { ($0, until) } }
    }
    public func bearer(_ key: String, url: URL?) throws -> String {
        guard key == Self.reference else { return key }
        guard let url,
            ["https://api.openai.com/v1/responses", "wss://api.openai.com/v1/responses"].contains(url.absoluteString),
            let (token, expiry) = lock.withLock({ current }), expiry > Date()
        else {
            throw ProviderError.invalidConfig("Reconnect ChatGPT in Settings.")
        }
        return token
    }
}
