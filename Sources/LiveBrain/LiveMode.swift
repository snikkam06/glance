import Foundation
import Combine
import SkySteerCore

/// Contains only timings, counters and transport state. No content survives the session.
@MainActor public final class LivePerformance: ObservableObject {
    public static let shared = LivePerformance()
    /// From Send or the final transcript to the first dispatch. Early navigation
    /// can precede the final transcript, in which case this is negative.
    @Published public private(set) var firstAction: Int?
    @Published public private(set) var firstOutput: Int?
    @Published public private(set) var duration: Int?
    /// From sending a request to its first complete line, latest turn.
    @Published public private(set) var firstCommand: Int?
    /// From one command's input to the next one's, median over the task.
    @Published public private(set) var betweenActions: Int?
    /// Handing over and encoding the picture of the latest turn.
    @Published public private(set) var picture: Int?
    private var lastAction: Double?, gaps: [Double] = []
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
    private weak var connection: (any LiveTransport)?
    public init() {}
    func attach(_ socket: (any LiveTransport)?) {
        connection = socket
        lastStats = nil
        transport = socket == nil ? "HTTPS" : "Connecting"
    }
    private var lastStats: TransportStats?
    /// Of the running session, or of the last one. Nil for a connection that does not keep them.
    public var connectionStats: TransportStats? {
        let stats = connection?.stats ?? lastStats
        return stats?.launches == 0 ? nil : stats
    }
    public var status: String {
        guard let connection else { return transport }
        if connection.isReady { return connection.name + " connected" }
        return transport == connection.name ? "Reconnecting" : transport
    }
    func begin(_ at: Double) {
        started = at
        previews = 0
        (duration, firstAction, firstOutput) = (nil, nil, nil)
        (firstCommand, betweenActions, picture, lastAction, gaps) = (nil, nil, nil, nil, [])
        (requestedEffort, planningTurns, reviewTurns) = (nil, 0, 0)
        (requests, localActions, estimatedSavings, repeats) = (0, 0, 0, 0)
    }
    func finish() {
        if let started { duration = Int(max(0, nowMs() - started)) }
        started = nil
    }
    func stop() { lastStats = connection?.stats; connection = nil; transport = "Idle"; finish() }
    func request(effort: String, stage: AdaptiveWork.Stage, verifying: Bool) {
        requests += 1
        requestedEffort = effort
        if stage == .planning { planningTurns += 1 }
        if stage == .reviewing || verifying { reviewTurns += 1 }
    }
    func pictured(_ frame: LiveFrame) {
        if let capture = frame.captureMs, let encode = frame.encodeMs { picture = Int((capture + encode).rounded()) }
    }
    func commanded(_ ms: Double) { firstCommand = Int(max(0, ms)) }
    /// One command's first input, however many events it takes.
    func acted(at time: Double) {
        if let lastAction {
            gaps.append(time - lastAction)
            betweenActions = Int(gaps.sorted()[gaps.count / 2].rounded())
        }
        lastAction = time
    }
    func previews(_ count: Int) { previews += count }
    func posted(at time: Double) {
        guard firstAction == nil, let started else { return }
        firstAction = Int((time - started).rounded())
    }
    /// `transport` is the lasting connection the reply came over. Nil is a request of its own.
    func first(_ ms: Double, transport: String?) {
        firstOutput = Int(max(0, ms))
        self.transport = transport ?? "HTTPS"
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
                if checked < fallback {
                    let result = await settled(at: fallback, valid: valid)
                    return valid() ? result : latest
                }
                return latest
            }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return nil }
        }
        return latest
    }
}

/// Compare progress at decision boundaries. Exact actions are transient, never serialized.
struct ProgressWatch {
    /// A sparse color sample prevents an equal-brightness submenu from being
    /// mistaken for the previous screen. Do not retain the capture itself.
    struct Colors {
        private var samples: [UInt8] = []

        init(_ frame: LiveFrame) {
            guard frame.width > 0, frame.height > 0,
                  frame.pixels.count == frame.width * frame.height * 4 else { return }
            for y in stride(from: 0, to: frame.height, by: 16) {
                for x in stride(from: 0, to: frame.width, by: 16) {
                    let i = (y * frame.width + x) * 4
                    samples.append(frame.pixels[i])
                    samples.append(frame.pixels[i + 1])
                    samples.append(frame.pixels[i + 2])
                }
            }
        }

        func matches(_ other: Colors) -> Bool {
            guard samples.count == other.samples.count else { return false }
            var hits = 0
            for i in stride(from: 0, to: samples.count, by: 3) {
                if (i...i + 2).contains(where: { abs(Int(samples[$0]) - Int(other.samples[$0])) > 6 }) {
                    hits += 1
                    if hits >= 6 { return false }
                }
            }
            return true
        }
    }

    struct Entry {
        let action: LiveCommand
        let pid: Int32?
        let window: Int?
        let focus: ElementRef?
        let image: [UInt8]
        let geometry: LiveGeometry
        var menu = false
        var colors: Colors?

        func sameContext(as other: Entry) -> Bool {
            guard pid == other.pid, window == other.window, focus == other.focus,
                  geometry == other.geometry, !SceneClock.differs(image, other.image) else { return false }
            if let colors, let prior = other.colors, !colors.matches(prior) { return false }
            return true
        }

        func matches(_ other: Entry) -> Bool {
            guard sameContext(as: other) else { return false }
            if action == other.action { return true }
            // Minor re-aiming on the same menu row must not restart the retry
            // budget. Keep exact comparisons for other work such as drawing.
            guard menu || other.menu else { return false }
            switch (action, other.action) {
            case let (.click(x, y, a), .click(u, v, b)):
                return a == b && abs(x - u) <= 6 && abs(y - v) <= 3
            case let (.move(x, y), .move(u, v)):
                return abs(x - u) <= 6 && abs(y - v) <= 3
            default: return false
            }
        }
    }
    private var entries: [Entry] = []
    fileprivate struct Route {
        let commands: [LiveCommand]
        let pid: Int32
        let geometry: LiveGeometry
        let screen: [UInt8]

        func resembles(_ other: Route) -> Bool {
            guard pid == other.pid, geometry == other.geometry, commands.count == other.commands.count else { return false }
            for (lhs, rhs) in zip(commands, other.commands) {
                switch (lhs, rhs) {
                case let (.move(x, y), .move(u, v)):
                    guard abs(x - u) <= 32, abs(y - v) <= 32 else { return false }
                case let (.click(x, y, a), .click(u, v, b)):
                    guard a == b, abs(x - u) <= 12, abs(y - v) <= 5 else { return false }
                default: guard lhs == rhs else { return false }
                }
            }
            // Allow a transient panel, focus ring or highlight to differ. This
            // is deliberately weaker than the check which can block input.
            var changes = 0
            for i in screen.indices where abs(Int(screen[i]) - Int(other.screen[i])) > 12 {
                changes += 1
                if changes > screen.count / 16 { return false }
            }
            return true
        }
    }
    private var routes: [Route] = []

    /// Unlike the advisory route check, this budget is per document, on a
    /// matching screen, and is consulted *before* dispatch, even mid-reply.
    struct Visit {
        fileprivate let route: Route
        fileprivate let window: Int
        fileprivate let focus: ElementRef?
        fileprivate let menu: Bool
        fileprivate let point: CGPoint?
        let colors: Colors

        fileprivate func sameSurface(as other: Visit) -> Bool {
            window == other.window && focus == other.focus && route.pid == other.route.pid &&
                route.geometry == other.route.geometry && !SceneClock.differs(route.screen, other.route.screen) &&
                colors.matches(other.colors)
        }

        func matches(_ other: Visit) -> Bool {
            guard route.resembles(other.route), sameSurface(as: other) else { return false }
            if case .move(let x, let y) = route.commands.first, case .move(let u, let v) = other.route.commands.first {
                return abs(x - u) <= 12 && abs(y - v) <= 5
            }
            return true
        }
    }
    private var visits: [Visit] = []
    private var denied: [Visit] = []
    private var navigationStalled = false
    private var missedMenu: Visit?

    /// A change of verb at the same target must not bypass the menu's
    /// recipient check. Only a new model action can cause another attempt.
    mutating func missed(_ visit: Visit?, native: Bool = false) {
        if let visit, visit.menu || native { missedMenu = visit }
    }

    func retryingMenu(_ visit: Visit?) -> Bool {
        guard let visit, let missedMenu, let point = visit.point, let previous = missedMenu.point,
              abs(point.x - previous.x) <= 12, abs(point.y - previous.y) <= 5 else { return false }
        return missedMenu.sameSurface(as: visit)
    }

    /// Standalone shortcuts can open a menu or search panel too. Leave field
    /// editing, traversal, dismissal and confirmation out of this budget.
    private static func isShortcut(_ command: LiveCommand) -> Bool {
        guard case .key(let chord) = command, !LiveKeys.keepsFocus(chord),
              !["escape", "tab", "return", "numpadenter"].contains(chord.key) else { return false }
        return !chord.modifiers.contains(.cmd) || !LiveKeys.edits(command)
    }

    func visit(_ step: Step, after previous: LiveCommand?, pid: Int32?, windows: [WindowStamp],
               focus: ElementRef?, frame: LiveFrame) -> Visit? {
        guard let pid, let window = windows.first(where: { !$0.isOwn && $0.pid == pid && $0.layer == 0 }),
              frame.signature.count == Signature.columns * Signature.rows else { return nil }
        let commands: [LiveCommand]
        var menu = step.name == "menu"
        switch step.command {
        case .click(_, _, let kind):
            menu = menu || kind == .right
            commands = [step.command]
        case .move: commands = [step.command]
        case .hold, .drag:
            guard missedMenu != nil else { return nil }
            commands = [step.command]
        case .key:
            if let previous, case .move = previous { commands = [previous, step.command] }
            else if Self.isShortcut(step.command) { commands = [step.command] }
            else { return nil }
        default: return nil
        }
        return Visit(route: Route(commands: commands, pid: pid, geometry: frame.geometry, screen: frame.signature),
                     window: window.id, focus: step.command.usesKeyboard ? focus : nil, menu: menu,
                     point: step.coordinates.first.map { CGPoint(x: $0.0, y: $0.1) }, colors: Colors(frame))
    }

    mutating func blocks(_ visit: Visit) -> Bool {
        if denied.contains(where: { $0.matches(visit) }) {
            navigationStalled = true
            return true
        }
        let limit = visit.route.commands.last?.usesKeyboard == true ? 3 : 2
        guard visits.filter({ $0.matches(visit) }).count >= limit else { return false }
        denied = Array((denied + [visit]).suffix(4))
        return true
    }

    mutating func dispatched(_ command: LiveCommand, visit: Visit?, native: Bool) {
        missedMenu = nil
        // Typing into a panel proves nothing about whether the app accepted
        // the text. A different screen or focus already distinguishes visits.
        switch command {
        case .scroll, .drag, .hold:
            visits.removeAll()
            denied.removeAll()
        default: break
        }
        guard let visit, visit.menu || native || command.usesKeyboard ||
            visits.contains(where: { $0.matches(visit) }) else { return }
        visits = Array((visits + [visit]).suffix(12))
    }

    /// Intervening clicks and slight aim changes can hide repeated attempts
    /// to open the same menu. Advise a different route without treating a
    /// similar screen as proof that an edit failed or should be repeated.
    mutating func recurringRoute(_ batch: [LiveCommand], pid: Int32?, frame: LiveFrame) -> Bool {
        guard let pid, frame.signature.count == Signature.columns * Signature.rows else { routes.removeAll(); return false }
        // Compare how the control was opened, even when the reply first
        // dismissed an old panel or continued with a different query.
        var commands: [LiveCommand] = []
        opening: for command in batch {
            switch command {
            case .key(let chord) where commands.isEmpty && chord.description == "escape": continue
            case .move, .click, .key: commands.append(command)
            case .type: break opening
            default: routes.removeAll(); return false
            }
        }
        guard commands.contains(where: { $0.isPointer || Self.isShortcut($0) }) else { return false }
        let route = Route(commands: commands, pid: pid, geometry: frame.geometry, screen: frame.signature)
        let repeated = routes.filter { $0.resembles(route) }.count >= 2
        if repeated { routes.removeAll { $0.resembles(route) } }
        routes.append(route)
        routes = Array(routes.suffix(10))
        return repeated
    }
    private var refused: Entry?
    private(set) var strikes = 0
    private(set) var labelFailures = 0
    var stalled: Bool { navigationStalled || strikes >= 2 || labelFailures >= 3 }
    mutating func failedCondition() { labelFailures += 1 }
    /// Another try for the task, not for the route: what was refused before stays refused on the same screen.
    mutating func goOn() { (navigationStalled, strikes, labelFailures) = (false, 0, 0) }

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
        if let refused, !refused.matches(entry) {
            switch entry.action {
            case .type where refused.sameContext(as: entry): break
            default: self.refused = nil; strikes = 0
            }
        }
        entries = Array((entries + [entry]).suffix(12))
        labelFailures = 0
    }
}
