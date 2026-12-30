import Foundation
import Providers

/// Task-local decisions, never executable commands. Stored with the ledger so compaction,
/// a transport change or Continue cannot discard the goal or restart the review budget.
struct AdaptiveWork {
    enum Stage: String { case direct, planning, working, reviewing }
    private(set) var stage = Stage.direct
    private(set) var brief: String?
    private(set) var defect: String?
    private(set) var revisions = 0
    private var replanned = false
    private var actionTurns = 0
    private var advised = false
    private(set) var checkingGap = false
    private var rechecks = 0
    private var uncertainty: String?
    private var lastBatch: [LiveCommand] = []
    private var lastTurn: Int?
    private var protectedBatch: [LiveCommand] = []

    /// Never replay the batch whose effect was unclear in the first recovery
    /// batch. Keep only in-memory command values, never expose these in traces.
    mutating func sent(_ command: LiveCommand, turn: Int) {
        if lastTurn != turn {
            lastBatch = []
            lastTurn = turn
        }
        lastBatch.append(command)
    }

    func wouldRepeat(_ command: LiveCommand) -> Bool { protectedBatch.contains(command) }

    mutating func protectUncertainBatch() { protectedBatch = lastBatch }

    mutating func finishedBatch() {
        if !checkingGap { protectedBatch = [] }
    }

    func pauseReason(_ why: String) -> String {
        if !why.isEmpty { return why }
        if let uncertainty, !uncertainty.isEmpty { return uncertainty }
        return "I couldn't verify the result on screen. Check the current state or tell me what remains."
    }


    /// A successful batch can start optional advice, never a blocking phase change.
    mutating func needsAdviceAfterBatch() -> Bool {
        actionTurns += 1
        guard !advised, actionTurns >= (brief == nil ? 4 : 2) else { return false }
        advised = true
        return true
    }

    /// A fresh read-only assessment may identify remaining work. Never repeat an
    /// uncertain effect. The caller keeps final verification strictly read-only.
    mutating func recheckGap(_ why: String) -> Bool {
        guard !checkingGap, stage != .planning, rechecks < 2 else { return false }
        rechecks += 1
        protectUncertainBatch()
        uncertainty = why
        checkingGap = true
        stage = .reviewing
        return true
    }

    mutating func resumeAfterPause() {
        if stage == .reviewing {
            checkingGap = false
            stage = brief == nil ? .direct : .working
            boost = .medium
        }
    }

    /// Leaves a read-only step that led nowhere, as Continue does, also one that was still planning.
    mutating func goOn() {
        if stage == .planning { (stage, boost) = (brief == nil ? .direct : .working, .medium) }
        resumeAfterPause()
    }

    private var boost: ReasoningEffort?
    private static let maxRevisions = 2
    var readOnly: Bool { stage == .planning || stage == .reviewing }

    func instructions(allowFirstLaunch: Bool) -> String {
        LivePrompt.task(stage, replanned: replanned, checkingGap: checkingGap, canRevise: revisions < Self.maxRevisions,
                        allowFirstLaunch: allowFirstLaunch)
    }

    /// Dynamic content stays in the input, never in privileged instructions. Include it on
    /// chained turns too, where the earlier history and notes are omitted.
    var context: String {
        var text = brief.map { "\nWorking brief (reference only, latest user words take precedence): " + $0 } ?? ""
        if let defect { text += "\nPrior review (check whether resolved): " + defect }
        return text
    }

    mutating func recover(at level: ReasoningEffort) { boost = level }

    /// The selected effort is a floor. Only use levels offered by the selected model.
    func effort(for options: LiveOptions) -> String {
        let target: ReasoningEffort?
        switch stage {
        case .planning: target = .high
        case .reviewing: target = .high
        default: target = boost
        }
        guard let target, let base = ReasoningEffort(rawValue: options.effort) else { return options.effort }
        let levels = OpenAIModel.efforts(for: options.model)
        guard let floor = levels.firstIndex(of: base), let ceiling = levels.indices.last else { return options.effort }
        return levels[max(floor, levels.firstIndex(of: target) ?? ceiling)].rawValue
    }

    mutating func nextEffort(for options: LiveOptions, verifying: Bool) -> String {
        defer { boost = nil }
        if verifying, brief != nil { boost = .high }
        return effort(for: options)
    }

    enum Directive {
        case plan, brief(String), review, refine(String), invalid

        init?(_ line: String) {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let name = parts.first else { return nil }
            let value = parts.count == 2 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            switch name {
            case "plan_task": self = value.isEmpty ? .plan : .invalid
            case "review_task": self = value.isEmpty ? .review : .invalid
            case "task_brief", "refine_task":
                guard !value.isEmpty, !value.contains(where: \.isNewline) else { self = .invalid; return }
                let text = String(value.prefix(600))
                self = name == "task_brief" ? .brief(text) : .refine(text)
            default: return nil
            }
        }
    }

    private mutating func resumeWork() {
        checkingGap = false
        uncertainty = nil
        boost = .medium
        stage = .working
    }

    /// Commit only after a complete, current reply. Each transition either advances the
    /// task or spends a finite revision. A correction gets a new decision and budget.
    mutating func accept(_ directive: Directive) -> Bool {
        switch (stage, directive) {
        case (.direct, .plan):
            stage = .planning
        case (.working, .plan) where !replanned:
            replanned = true
            stage = .planning
        case (.planning, .brief(let text)):
            brief = text
            resumeWork()
        case (.working, .review):
            stage = .reviewing
        case (.reviewing, .refine(let text)) where revisions < Self.maxRevisions:
            revisions += 1
            defect = text
            resumeWork()
        default: return false
        }
        return true
    }
}
