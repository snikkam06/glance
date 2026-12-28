import Foundation
import Providers

/// The conversation of one task over Anthropic's Messages API. The server keeps nothing between requests, so each one
/// carries the turns before it, word for word: the model still has the screens it acted on, and Anthropic's prompt cache
/// answers for everything but the newest turn. Only a reply that ended normally becomes part of it, so nothing of an
/// interrupted one can reach a later request.
final class ClaudeConversation: LiveTransport, @unchecked Sendable {
    typealias Object = [String: Any]

    private let key: String, session: URLSession, maxPictures: Int
    private let lock = NSLock()
    /// What the next request goes on from, and the number its chain has to name.
    private var turns: [Object] = [], number = 0, closed = false

    init(key: String, session: URLSession = LiveAPI.session, maxPictures: Int = ClaudeCode.maxPictures) {
        (self.key, self.session, self.maxPictures) = (key, session, maxPictures)
    }

    var name: String { "HTTPS" }
    /// There is no connection to wait for.
    var isReady: Bool { lock.withLock { !closed } }
    var stats: TransportStats { TransportStats() }
    func open() {}
    func close() { lock.withLock { (turns, closed) = ([], true) } }
    func steering() -> LiveSteering? { nil }

    func respond(_ request: LiveRequest, steering: LiveSteering?, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        try Task.checkCancellation()
        let (known, ticket) = try lock.withLock { () -> ([Object], Int) in
            guard !closed else { throw CancellationError() }
            defer { (turns, number) = ([], number + 1) }
            let goesOn = request.chain.map { $0.link == number && $0.pictures + request.pictures(chained: true) <= maxPictures } ?? false
            return (goesOn ? turns : [], number + 1)
        }
        let chain = known.isEmpty ? nil : request.chain
        let messages = known + [["role": "user", "content": request.claudeContent(chain: chain)]]
        // The same in every request of the task, or the cache would have to start over.
        let sending = try ClaudeAPI.request(options: request.options, key: key, instructions: ClaudeCode.instructions(request.options, preview: false),
                                            messages: Self.cached(messages))
        var lines = 0
        let reply = try await ClaudeAPI.read(sending, log: log, isChained: chain != nil, session: session, onFirst: onFirst) {
            lines += 1
            onLine($0)
        }
        try Task.checkCancellation()
        // An empty text would be refused.
        let kept = reply.filter { $0["type"] as? String != "text" || ($0["text"] as? String)?.contains { !$0.isWhitespace } == true }
        guard kept.contains(where: { $0["type"] as? String == "text" }) else { return nil }
        let isKept = lock.withLock { () -> Bool in
            guard number == ticket, !closed else { return false }
            turns = messages + [["role": "assistant", "content": kept]]
            return true
        }
        guard isKept else { return nil }
        return LiveSocket.Chain(responseID: String(ticket), lane: "https", link: ticket,
                                pictures: (chain?.pictures ?? 0) + request.pictures(chained: chain != nil), lines: lines)
    }

    /// Everything up to the newest turn is kept for the next request, which begins with the same words and pictures.
    static func cached(_ messages: [Object]) -> [Object] {
        guard var last = messages.last, var content = last["content"] as? [Object], !content.isEmpty else { return messages }
        content[content.count - 1]["cache_control"] = ["type": "ephemeral"]
        last["content"] = content
        return messages.dropLast() + [last]
    }
}
