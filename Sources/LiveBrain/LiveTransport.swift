import Foundation

/// A session's lasting connection to a model. The turn loop, input gate, previews and context rules know only this, so
/// what makes one provider fast (staying connected, going on from the last reply, running each line as it arrives) is
/// there for every provider that can keep a conversation open.
protocol LiveTransport: AnyObject, Sendable {
    /// For the performance panel. A fixed name.
    var name: String { get }
    var isReady: Bool { get }
    var stats: TransportStats { get }
    /// Makes sure a connection is there or on its way. Never waits and sends no task content.
    func open()
    func close()
    /// Corrections into a running reply, where the provider answers them safely.
    func steering() -> LiveSteering?
    /// Sends one request and hands over each complete line as it arrives. Returns what the next request may go on from.
    /// Cancelling the calling task drops the rest of the reply: none of it can reach a later request.
    func respond(_ request: LiveRequest, steering: LiveSteering?, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> LiveSocket.Chain?
}

/// Timings and counts only.
public struct TransportStats: Equatable, Sendable {
    /// Of the latest launch, in ms: starting the process, the protocol handshake, and the first session with its settings.
    public var processMs: Double?, initializeMs: Double?, sessionMs: Double?
    public var launches = 0, recoveries = 0
    /// Requests that found the connection open, and those that went on in the same conversation.
    public var requests = 0, reused = 0, continued = 0
    /// Of the latest request: making its message, and writing it out.
    public var encodeMs: Double?, dispatchMs: Double?
    /// Of the latest complete reply, thinking included.
    public var inputTokens: Int?, cachedTokens: Int?, thoughtTokens: Int?, outputTokens: Int?, tokensPerSecond: Double?
}

extension LiveSocket: LiveTransport {
    var name: String { "WebSocket" }
    var stats: TransportStats { TransportStats() }
}
