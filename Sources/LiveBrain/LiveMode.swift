import Foundation
import Combine
import SkySteerCore

/// Contains only timings, counters and transport state. No content survives the session.
@MainActor public final class LivePerformance: ObservableObject {
    public static let shared = LivePerformance()
    @Published public private(set) var firstOutput: Int?
    @Published public private(set) var duration: Int?
    @Published public private(set) var requests = 0
    @Published public private(set) var requestedEffort: String?
    @Published public private(set) var planningTurns = 0
    @Published public private(set) var reviewTurns = 0
    @Published public private(set) var localActions = 0
    @Published public private(set) var previews = 0
    @Published public private(set) var estimatedSavings = 0
    @Published public private(set) var repeats = 0
    @Published public private(set) var started: Double?
    @Published public private(set) var transport = "Idle"
    private weak var connection: LiveSocket?
    public init() {}
    func attach(_ socket: LiveSocket?) {
        connection = socket
        transport = socket == nil ? "HTTPS" : "Connecting"
    }
    public var status: String {
        if connection?.isReady == true { return "WebSocket connected" }
        return transport == "WebSocket" ? "Reconnecting" : transport
    }
    func begin(_ at: Double) {
        started = at
        previews = 0
        (duration, firstOutput) = (nil, nil)
        (requestedEffort, planningTurns, reviewTurns) = (nil, 0, 0)
        (requests, localActions, estimatedSavings, repeats) = (0, 0, 0, 0)
    }
    func finish() {
        if let started { duration = Int(max(0, nowMs() - started)) }
        started = nil
    }
    func stop() { connection = nil; transport = "Idle"; finish() }
    func request(effort: String, stage: AdaptiveWork.Stage, verifying: Bool) {
        requests += 1
        requestedEffort = effort
        if stage == .planning { planningTurns += 1 }
        if stage == .reviewing || verifying { reviewTurns += 1 }
    }
    func previews(_ count: Int) { previews += count }
    func first(_ ms: Double, websocket: Bool) {
        firstOutput = Int(max(0, ms))
        transport = websocket ? "WebSocket" : "HTTPS"
    }
    func local(_ count: Int = 1, avoided: Int = 1) {
        localActions += count
        estimatedSavings += avoided
    }
    func blocked() { repeats += 1 }
}

/// Latest-only scene state. No capture buffer is retained. Updated on the capture queue,
/// even when the agent is waiting on the network or executing a command.
final class SceneClock: @unchecked Sendable {
    struct Snapshot {
        var id = -1
        var changed = 0.0
        var samples = 0
        var signature = [UInt8]()
        var geometry: LiveGeometry?
    }
    private let lock = NSLock()
    private var state = Snapshot()
    var current: Snapshot { lock.withLock { state } }

    func see(_ frame: LiveFrame) {
        lock.withLock {
            guard frame.id > state.id else { return }
            if state.geometry != frame.geometry || Self.differs(frame.signature, state.signature) {
                state.changed = frame.capturedAt
                state.signature = frame.signature
                state.geometry = frame.geometry
                state.samples = 0
            }
            state.id = frame.id
            state.samples += 1
        }
    }

    static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == Signature.columns * Signature.rows, b.count == a.count else { return true }
        var hits = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 12 {
            hits += 1
            if hits >= 6 { return true }
        }
        return false
    }
}

extension LiveFrameSource {
    /// Only shorten the normal settle when a material post-input change has held for a second sample.
    /// Continued motion has a hard deadline, so e.g. a video cannot starve the model of new frames.
    func ready(after input: Double, since frame: LiveFrame, settle: Double, switched: Bool,
               valid: @escaping @Sendable () -> Bool) async -> LiveFrame? {
        let clock = (self as? LiveScreen)?.scene ?? SceneClock()
        let quiet = switched ? 82.0 : 38.0
        let fallback = input + (switched ? max(settle, 180) : settle)
        let deadline = input + (switched ? 680 : 250)
        while valid(), !Task.isCancelled {
            let checked = checkedAt
            guard let next = latest else { return nil }
            clock.see(next)
            let state = clock.current
            let changed = next.capturedAt > input && next.geometry == frame.geometry && next.differsMaterially(from: frame)
            if changed, state.id == next.id, checked >= max(input, state.changed) + quiet,
               checked > next.capturedAt || state.samples >= 2 { return next }
            if !changed, checked >= fallback { return next }
            if nowMs() >= deadline {
                if checked < fallback { return await settled(at: fallback) }
                return latest
            }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return nil }
        }
        return latest
    }
}

/// Compare progress at decision boundaries. Exact actions are transient, never serialized.
struct ProgressWatch {
    struct Entry {
        let action: LiveCommand
        let pid: Int32?
        let window: Int?
        let focus: ElementRef?
        let image: [UInt8]
        let geometry: LiveGeometry

        func matches(_ other: Entry) -> Bool {
            pid == other.pid && window == other.window && focus == other.focus && action == other.action &&
            geometry == other.geometry && !SceneClock.differs(image, other.image)
        }
    }
    private var entries: [Entry] = []
    private var refused: Entry?
    private(set) var strikes = 0
    private(set) var labelFailures = 0
    var stalled: Bool { strikes >= 2 || labelFailures >= 3 }
    mutating func failedCondition() { labelFailures += 1 }

    mutating func repeats(_ attempt: Entry) -> Bool {
        // Catch A-A-A, A-B-A-B-A, and longer navigation cycles, only on the same screen.
        if refused?.matches(attempt) == true { strikes += 1; return true }
        for period in 1...6 where entries.count >= period * 2 {
            let start = entries.count - period * 2
            guard entries[start].matches(attempt),
                  (0..<period).allSatisfy({ entries[start + $0].matches(entries[start + period + $0]) }) else { continue }
            refused = attempt
            strikes += 1
            return true
        }
        return false
    }
    mutating func sent(_ entry: Entry) {
        if let refused, !refused.matches(entry) { self.refused = nil; strikes = 0 }
        entries = Array((entries + [entry]).suffix(12))
        labelFailures = 0
    }
}
