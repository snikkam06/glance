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
        /// Claude on Anthropic's own API, billed to the user's key.
        case claudeAPI = "claude-api"
    }

    /// How to reach the models. Replaced in tests.
    struct Connections: Sendable {
        var connect: @Sendable () throws -> any ResponsesChannel = { try ResponsesSocket(apiKey: PlanAccess.reference) }
        /// Nil starts the provider's own CLI.
        var agent: (@Sendable (String) throws -> any AgentChannel)?
        var reader: LiveReader?
        /// Only for the API. Held in memory and never part of a report.
        var key = ""
        /// Where to keep the drawn screens and the replies to them, for finding out why a task failed.
        var recordings: String?
    }

    struct Trial {
        let scene: BenchmarkScene, isCold: Bool
        var succeeded = false, wrong = 0, turns = 0, ending = "timeout"
        /// All in ms. The first four are per request, the first input and the total from the user's words.
        var firstOutput: [Double] = [], firstCommand: [Double] = [], between: [Double] = []
        var firstInput: Double?, total = 0.0, recovery: Double?
        var stats: TransportStats?, tiers: [String] = []
        /// One for each request, from the same content-free trace the app keeps.
        var requests: [Request] = []
    }

    /// When things happened in one request, in ms after it was sent, and what it cost.
    struct Request: Equatable {
        /// Since the words, the last input, or the reply before it: what Glance itself took to get here.
        var prepared: Double?
        var accepted: Double?, thought: Double?, output: Double?, command: Double?, input: Double?, done: Double?
        var bytes = 0, commands = 0, isChained = false
        var tokens: (input: Int, cached: Int, thought: Int, output: Int) = (0, 0, 0, 0)

        static func == (a: Request, b: Request) -> Bool {
            a.prepared == b.prepared && a.accepted == b.accepted && a.thought == b.thought && a.output == b.output && a.command == b.command
                && a.input == b.input && a.done == b.done && a.bytes == b.bytes && a.commands == b.commands && a.isChained == b.isChained
                && a.tokens == b.tokens
        }

        /// Reads the lines of a trace. Every provider writes the same events, so they are measured alike.
        static func read(_ lines: [Substring]) -> [Request] {
            var requests: [Int: Request] = [:], sentAt: [Int: Double] = [:], order: [Int] = [], ready: Double?
            for line in lines {
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let name = event["event"] as? String, let at = event["t_ms"] as? Double else { continue }
                func amount(_ key: String) -> Int { (event[key] as? NSNumber)?.intValue ?? 0 }
                if name == "words_used" { ready = event["sent_ms"] as? Double ?? at }
                // The first request of a task and the task itself share the numbering of the session.
                guard let number = event["request"] as? Int else { continue }
                if name == "request_sent", sentAt[number] == nil {
                    var request = Request()
                    (request.prepared, request.bytes, request.isChained) = (ready.map { at - $0 }, amount("body_bytes"), event["chained"] as? Bool ?? false)
                    (requests[number], sentAt[number]) = (request, at)
                    order.append(number)
                }
                guard var request = requests[number], let sent = sentAt[number] else { continue }
                switch name {
                case "request_accepted": request.accepted = request.accepted ?? at - sent
                case "first_thought": request.thought = request.thought ?? at - sent
                case "first_output": request.output = request.output ?? at - sent
                case "command_ready": request.command = request.command ?? at - sent
                case "command_executed":
                    request.commands += 1
                    if let posted = event["posted_ms"] as? Double {
                        request.input = request.input ?? posted - sent
                        ready = posted
                    }
                case "response_done":
                    request.done = at - sent
                    request.tokens = (amount("input_tokens"), amount("cached_tokens"), amount("thought_tokens"), amount("output_tokens"))
                default: break
                }
                requests[number] = request
            }
            return order.compactMap { requests[$0] }
        }
    }

    static let scenes: [BenchmarkScene] = [.simple, .sequence, .moved, .correction, .recall, .visual, .menu, .form, .browser, .cancel, .long]

    /// Rounds run one after the other, as a burst would measure the provider's queue. The first task of each round is
    /// given at once, the others when the connection is ready, as it is when the user has started Glance before.
    @MainActor public static func run(_ target: Target, options: LiveOptions, rounds: Int, only scene: String? = nil, key: String = "",
                                      recordings: String? = nil) async -> String {
        let only = scene.flatMap(BenchmarkScene.init)
        guard scene == nil || only.map(scenes.contains) == true else { return "Scenes: " + scenes.map(\.rawValue).joined(separator: ", ") }
        return await run(target, options: options, rounds: rounds, connections: Connections(key: key, recordings: recordings), only: only)
    }

    @MainActor static func run(_ target: Target, options: LiveOptions, rounds: Int, connections: Connections,
                               only scene: BenchmarkScene? = nil, among scenes: [BenchmarkScene] = scenes) async -> String {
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
        options.maxTurns = scene == .long ? 20 : 12
        options.continuesConversation = target == .geminiContinued
        let (provider, model, thinking) = (options.provider, options.model, options.thinking)
        let agent = connections.agent ?? { try AgentProcess(provider: provider, model: model, thinking: thinking, instructions: $0) }
        var requestAt = 0.0, hasCommand = false, sawMiddle = false, sawResult = false, changedAt: Double?
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glance-benchmark-" + UUID().uuidString)
        let log = try? LiveRunLog(folder: folder.path)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = connections.recordings.map { folder -> SessionRecorder in
            let toggle = RecordingSwitch()
            toggle.isOn = true
            return SessionRecorder(toggle: toggle, folder: folder, trace: nil)
        }
        let brain = LiveBrain(options: options, key: target == .chatGPT ? PlanAccess.reference : connections.key, frames: screen,
                              desktop: BenchmarkDesktop(screen), sink: screen, log: log, onEvent: { event in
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
        }, reader: connections.reader, connect: connections.connect, recorder: recorder, performance: metrics, agent: agent)
        brain.start()
        if !isCold {
            let limit = nowMs() + 15_000
            while !brain.isConnected, nowMs() < limit { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let start = nowMs()
        var spokenAt = start
        brain.submit(scene.instruction)
        while brain.isTaskOpen, nowMs() - start < 60_000, !Task.isCancelled {
            // Stop while the reply about the second screen is on its way, then ask for something new at once.
            if scene == .cancel, sawMiddle, changedAt == nil {
                try? await Task.sleep(for: .milliseconds(80))
                brain.stopTask(.cancelled)
                changedAt = nowMs()
                brain.submit("Click Finish. Check for Complete.")
            }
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
        if scene == .correction || scene == .cancel { trial.recovery = changedAt.flatMap { at in inputs.last { $0 > at }.map { $0 - at } } }
        else { trial.between = zip(inputs.dropFirst(), inputs).map { $0 - $1 } }
        trial.succeeded = inputs.count == scene.steps && trial.wrong == 0 && sawResult && ["finished", "answered"].contains(trial.ending)
            && (![.correction, .cancel].contains(scene) || changedAt != nil)
        if let path = log?.path, let text = try? String(contentsOfFile: path, encoding: .utf8) {
            trial.requests = Request.read(text.split(separator: "\n"))
        }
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
            guard let middle = percentile(values, 0.5), let high = percentile(values, 0.9), let highest = percentile(values, 0.95) else { return "" }
            return " \(name)=\(Int(middle.rounded()))/\(Int(high.rounded()))/\(Int(highest.rounded()))"
        }
        var lines = trials.map { trial -> String in
            let ms = { (value: Double?) in value.map { String(Int($0.rounded())) } ?? "-" }
            var line = "trial target=\(target.rawValue) scene=\(trial.scene.rawValue) cold=\(trial.isCold) ok=\(trial.succeeded) wrong=\(trial.wrong) "
                + "turns=\(trial.turns) ending=\(trial.ending) first_input=\(ms(trial.firstInput)) total=\(ms(trial.total)) recovery=\(ms(trial.recovery))"
            func list(_ name: String, _ values: [String]) -> String { " \(name)=" + values.joined(separator: ",") }
            line += list("first_output", trial.firstOutput.map { ms($0) }) + list("first_command", trial.firstCommand.map { ms($0) })
                + list("between", trial.between.map { ms($0) })
            let requests = trial.requests
            line += list("prepared", requests.map { ms($0.prepared) }) + list("accepted", requests.map { ms($0.accepted) })
                + list("thinking_at", requests.map { ms($0.thought) }) + list("output_at", requests.map { ms($0.output) })
                + list("command_at", requests.map { ms($0.command) }) + list("input_at", requests.map { ms($0.input) })
                + list("done_at", requests.map { ms($0.done) }) + list("commands", requests.map { String($0.commands) })
                + list("bytes", requests.map { String($0.bytes) })
                + list("tokens", requests.map { "\($0.tokens.input):\($0.tokens.cached):\($0.tokens.thought):\($0.tokens.output)" })
            if let stats = trial.stats {
                line += " process=\(ms(stats.processMs)) handshake=\(ms(stats.initializeMs)) session=\(ms(stats.sessionMs)) launches=\(stats.launches)"
                    + " recoveries=\(stats.recoveries) reused=\(stats.reused)/\(stats.requests) continued=\(stats.continued)"
                    + " encode=\(ms(stats.encodeMs)) dispatch=\(ms(stats.dispatchMs)) tokens_per_s=\(ms(stats.tokensPerSecond))"
                    + " input=\(stats.inputTokens ?? 0) cached=\(stats.cachedTokens ?? 0) thought=\(stats.thoughtTokens ?? 0) output=\(stats.outputTokens ?? 0)"
            }
            if !trial.tiers.isEmpty { line += " speed=" + Set(trial.tiers).sorted().joined(separator: ",") }
            return line
        }
        lines.append("# median/p90/p95 in ms. target=\(target.rawValue) model=\(options.model) thinking=\(options.thinking ?? options.effort) requested_speed=\(target == .chatGPT ? options.tier : "-")")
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
