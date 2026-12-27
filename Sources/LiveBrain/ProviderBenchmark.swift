import Foundation
import Providers

/// The same synthetic tasks for each way to reach a model, through the real loop, checks and input gate. The screen is
/// drawn in memory and input only counts clicks on it. The tests run it against made-up servers. With real models it
/// uses the user's plan, so the app runs it only when started for it.
public enum ProviderBenchmark {
    public enum Target: String, CaseIterable, Sendable {
        /// Gemini as it was: a process, a buffered reply and one command for every request.
        case geminiBefore = "gemini-before"
        /// Gemini with every request of a task in one conversation.
        case geminiContinued = "gemini-continued"
        case gemini, chatGPT = "chatgpt"
        /// Claude through the user's Claude Code CLI.
        case claude
    }

    /// How to reach the models. Replaced in tests.
    struct Connections: Sendable {
        var connect: @Sendable () throws -> any ResponsesChannel = { try ResponsesSocket(apiKey: PlanAccess.reference) }
        /// Nil starts the provider's own CLI.
        var agent: (@Sendable (String) throws -> any AgentChannel)?
        var reader: LiveReader?
    }

    struct Trial {
        let scene: BenchmarkScene, isCold: Bool
        var succeeded = false, wrong = 0, turns = 0, ending = "timeout"
        /// All in ms. The first four are per request, the first input and the total from the user's words.
        var firstOutput: [Double] = [], firstCommand: [Double] = [], between: [Double] = []
        var firstInput: Double?, total = 0.0, recovery: Double?
        var stats: TransportStats?, tiers: [String] = []
    }

    static let scenes: [BenchmarkScene] = [.simple, .sequence, .moved, .correction, .recall]

    /// Rounds run one after the other, as a burst would measure the provider's queue. The first task of each round is
    /// given at once, the others when the connection is ready, as it is when the user has started Glance before.
    @MainActor public static func run(_ target: Target, options: LiveOptions, rounds: Int, only scene: String? = nil) async -> String {
        let only = scene.flatMap(BenchmarkScene.init)
        guard scene == nil || only.map(scenes.contains) == true else { return "Scenes: " + scenes.map(\.rawValue).joined(separator: ", ") }
        return await run(target, options: options, rounds: rounds, connections: Connections(), only: only)
    }

    @MainActor static func run(_ target: Target, options: LiveOptions, rounds: Int, connections: Connections,
                               only scene: BenchmarkScene? = nil) async -> String {
        var trials: [Trial] = []
        for _ in 0..<max(1, rounds) {
            let all = [(.simple, true)] + scenes.map { ($0, false) } as [(BenchmarkScene, Bool)]
            for (scene, isCold) in scene.map({ [($0, false)] }) ?? all {
                let trial = await run(target, scene, isCold: isCold, options: options, connections: connections)
                trials.append(trial)
                // Signed out, out of quota or offline. More requests would not change that.
                if Task.isCancelled || trial.ending == "failed" && trial.firstOutput.isEmpty { return report(target, options, trials) }
            }
        }
        return report(target, options, trials)
    }

    @MainActor private static func run(_ target: Target, _ scene: BenchmarkScene, isCold: Bool, options: LiveOptions,
                                       connections: Connections) async -> Trial {
        final class Speeds: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func add(_ value: String) { lock.withLock { values.append(value) } }
            var all: [String] { lock.withLock { values } }
        }
        let screen = BenchmarkScreen(scene: scene), metrics = LivePerformance(), speeds = Speeds()
        let observer = NotificationCenter.default.addObserver(forName: ServiceSpeed.changed, object: nil, queue: nil) {
            if let speed = $0.object as? String { speeds.add(speed) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var trial = Trial(scene: scene, isCold: isCold), options = target == .geminiBefore ? options.oneShot() : options
        options.liveMode = target != .geminiBefore
        options.maxTurns = 12
        options.continuesConversation = target == .geminiContinued
        let (provider, model, thinking) = (options.provider, options.model, options.thinking)
        let agent = connections.agent ?? { try AgentProcess(provider: provider, model: model, thinking: thinking, instructions: $0) }
        var requestAt = 0.0, hasCommand = false, sawMiddle = false, sawResult = false, changedAt: Double?
        let brain = LiveBrain(options: options, key: target == .chatGPT ? PlanAccess.reference : "", frames: screen,
                              desktop: BenchmarkDesktop(screen), sink: screen, log: nil, onEvent: { event in
            switch event.kind {
            case .request:
                (requestAt, hasCommand) = (nowMs(), false)
                trial.turns += 1
                if event.frameID == 1 {
                    sawMiddle = true
                    if scene == .moved { screen.scheduleMove() }
                }
                if event.frameID == scene.steps { sawResult = true }
            case .firstDelta: trial.firstOutput.append(event.ms ?? 0)
            case .command:
                if !hasCommand { trial.firstCommand.append(nowMs() - requestAt) }
                hasCommand = true
            case .finished, .answered, .failed, .stopped, .finishedUnverified, .finishedWithoutAction, .asked:
                trial.ending = event.kind.rawValue
            default: break
            }
        }, reader: connections.reader, connect: connections.connect, performance: metrics, agent: agent)
        brain.start()
        if !isCold {
            let limit = nowMs() + 15_000
            while !brain.isConnected, nowMs() < limit { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let start = nowMs()
        var spokenAt = start
        brain.submit(scene.instruction)
        while brain.isTaskOpen, nowMs() - start < 60_000, !Task.isCancelled {
            if scene == .correction, sawMiddle, changedAt == nil {
                try? await Task.sleep(for: .milliseconds(120))
                guard brain.isTaskOpen, screen.result.step == 1 else { break }
                let ticket = brain.gate.advance(held: true)
                brain.holdForSpeech(ticket: ticket)
                try? await Task.sleep(for: .milliseconds(350))
                guard let accepted = brain.gate.advance(from: ticket, accept: true) else { break }
                spokenAt = nowMs()
                changedAt = spokenAt
                screen.clarify()
                brain.hearVoice("Actually, the right one instead.", ticket: accepted, original: ticket, enabled: true)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        trial.total = nowMs() - start
        // The speed is reported at the very end of a reply, which can be after the task's.
        let deadline = nowMs() + 160
        while target == .chatGPT, speeds.all.count < trial.turns, nowMs() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        trial.stats = metrics.connectionStats
        brain.shutdown()
        let inputs = screen.inputs
        trial.tiers = speeds.all
        trial.wrong = screen.result.errors
        trial.firstInput = inputs.first.map { $0 - start }
        // The pause for the correction is the user's.
        if scene == .correction { trial.recovery = changedAt.flatMap { at in inputs.last { $0 > at }.map { $0 - at } } }
        else { trial.between = zip(inputs.dropFirst(), inputs).map { $0 - $1 } }
        trial.succeeded = inputs.count == scene.steps && trial.wrong == 0 && sawResult && ["finished", "answered"].contains(trial.ending)
            && (scene != .correction || changedAt != nil)
        return trial
    }

    // MARK: Report

    /// The nearest rank. With few trials the 95th percentile is the slowest one.
    static func percentile(_ values: [Double], _ part: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[max(0, Int((part * Double(values.count)).rounded(.up)) - 1)]
    }

    private static func report(_ target: Target, _ options: LiveOptions, _ trials: [Trial]) -> String {
        func spread(_ name: String, _ values: [Double]) -> String {
            guard let middle = percentile(values, 0.5), let high = percentile(values, 0.95) else { return "" }
            return " \(name)=\(Int(middle.rounded()))/\(Int(high.rounded()))"
        }
        var lines = trials.map { trial -> String in
            let ms = { (value: Double?) in value.map { String(Int($0.rounded())) } ?? "-" }
            var line = "trial target=\(target.rawValue) scene=\(trial.scene.rawValue) cold=\(trial.isCold) ok=\(trial.succeeded) wrong=\(trial.wrong) "
                + "turns=\(trial.turns) ending=\(trial.ending) first_input=\(ms(trial.firstInput)) total=\(ms(trial.total)) recovery=\(ms(trial.recovery))"
            line += " first_output=\(trial.firstOutput.map { ms($0) }.joined(separator: ","))"
            if let stats = trial.stats {
                line += " process=\(ms(stats.processMs)) handshake=\(ms(stats.initializeMs)) session=\(ms(stats.sessionMs)) launches=\(stats.launches)"
                    + " recoveries=\(stats.recoveries) reused=\(stats.reused)/\(stats.requests) continued=\(stats.continued)"
                    + " encode=\(ms(stats.encodeMs)) dispatch=\(ms(stats.dispatchMs)) tokens_per_s=\(ms(stats.tokensPerSecond))"
                    + " input=\(stats.inputTokens ?? 0) cached=\(stats.cachedTokens ?? 0) thought=\(stats.thoughtTokens ?? 0) output=\(stats.outputTokens ?? 0)"
            }
            if !trial.tiers.isEmpty { line += " speed=" + Set(trial.tiers).sorted().joined(separator: ",") }
            return line
        }
        lines.append("# median/p95 in ms. target=\(target.rawValue) model=\(options.model) thinking=\(options.thinking ?? options.effort)")
        for (name, group) in [("cold", trials.filter(\.isCold)), ("warm", trials.filter { !$0.isCold })]
            + scenes.map({ scene in ("warm " + scene.rawValue, trials.filter { !$0.isCold && $0.scene == scene }) }) where !group.isEmpty {
            lines.append("\(name): ok=\(group.filter(\.succeeded).count)/\(group.count) wrong=\(group.map(\.wrong).reduce(0, +))"
                + spread("turns", group.map { Double($0.turns) })
                + spread("first_output", group.flatMap(\.firstOutput)) + spread("first_command", group.flatMap(\.firstCommand))
                + spread("first_input", group.compactMap(\.firstInput)) + spread("between", group.flatMap(\.between))
                + spread("recovery", group.compactMap(\.recovery)) + spread("total", group.map(\.total)))
        }
        return lines.joined(separator: "\n")
    }
}
