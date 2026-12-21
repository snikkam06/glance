import Foundation

/// One optional, text-only request alongside execution. This lane has no command
/// parser, mouse, keyboard, screen capture or access to the command socket.
@MainActor final class StrategyAdvice {
    private var job: Task<Void, Never>?
    private var hint: String?
    private var ticket = 0, expires = 0

    func cancel() {
        job?.cancel()
        job = nil
        hint = nil
    }

    func start(options: LiveOptions, key: String, ledger: Ledger, gate: LiveGate,
               run: Int, turn: Int, read: @escaping LiveReader, log: LiveRunLog?) {
        cancel()
        guard gate.isCurrent(run), !gate.isSpeaking else { return }
        ticket = run
        expires = turn + 5
        let context = ledger.summary + ledger.work.context + "\n" + (ledger.notesBlock ?? "")
        var strategy = ledger.work
        strategy.recover(at: .high)
        let effort = strategy.effort(for: options)
        let settings = options
        job = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled, gate.isCurrent(run), !gate.isSpeaking else { return }
            var body: [String: Any] = [
                "model": settings.model, "stream": true, "store": false, "reasoning": ["effort": effort],
                "input": [["role": "user", "content": context]],
                "instructions": LivePrompt.strategy
            ]
            LiveAPI.applyTier(settings, to: &body)
            do {
                var request = try LiveAPI.request(options: settings, key: key, body: body)
                request.timeoutInterval = 8
                log?.write("strategy_started", ["effort": effort, "sent_tier": body["service_tier"] as? String ?? "omitted"])
                var lines = 0, result: String?
                try await read(request, nil, {}, { line in
                    lines += 1
                    if lines == 1, line.hasPrefix("goal_check "), !line.contains(where: \.isNewline) {
                        result = String(line.dropFirst("goal_check ".count).prefix(320))
                    }
                })
                guard !Task.isCancelled, gate.isCurrent(run), !gate.isSpeaking, lines == 1,
                      let result, !result.isEmpty else { return }
                self?.hint = result
            } catch { /* Optional advice must never delay or interrupt execution. */ }
        }
    }

    func take(run: Int, turn: Int) -> String? {
        guard ticket == run, turn <= expires else { cancel(); return nil }
        defer { hint = nil }
        return hint
    }
}
