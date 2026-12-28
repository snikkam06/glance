import LiveBrain
import SwiftUI

/// Model and effort for Claude, from what the user's Claude Code CLI offers their account. Loading them sends no prompt.
/// Glance has no sign-in of its own for Claude: the user signs in to Claude Code itself.
struct ClaudeFields<Check: View>: View {
    @ObservedObject var model: AppModel
    let check: Check
    @AppStorage("claudeModel") private var savedModel = ""
    @AppStorage("claudeEffort") private var savedEffort = ""
    @State private var catalog: ClaudeCatalog?
    @State private var problem: String?
    @State private var refresh = 0

    private var efforts: [String] { catalog?.models.first { $0.id == model.draft.claudeModel }?.efforts ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            HStack {
                if let catalog {
                    label("Model")
                    Picker("Claude model", selection: Binding(get: { model.draft.claudeModel }, set: { choose($0, in: catalog) })) {
                        ForEach(catalog.models) { Text($0.name).tag($0.id) }
                    }.labelsHidden()
                } else if let problem {
                    Text(problem).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Loading Claude models…").font(Theme.caption)
                }
                Spacer(minLength: 0)
                Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh Claude models").accessibilityLabel("Refresh Claude models")
                if catalog != nil && model.vision != .passed { check }
            }
            if !efforts.isEmpty {
                HStack {
                    label("Effort")
                    Picker("Effort", selection: Binding(get: { model.draft.claudeEffort ?? "" }, set: { effort in
                        savedEffort = effort
                        model.draft.claudeEffort = effort
                    })) {
                        ForEach(efforts, id: \.self) { Text($0 == "xhigh" ? "Extra high" : $0.capitalized).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                    Spacer(minLength: 0)
                }
            }
            if case .failed(let problem) = model.vision {
                Text(problem).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
            Text("Install [Claude Code](https://code.claude.com/docs/en/setup) and run `claude auth login` with your Claude plan. Glance never sees your sign-in, and this choice never uses an API key. Check Model uses your plan.")
                .font(Theme.caption).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: refresh) {
            (catalog, problem) = (nil, nil)
            do {
                let loaded = try await ClaudeCatalog.load()
                try Task.checkCancellation()
                guard model.draft.provider == .claude else { return }
                choose(savedModel, in: loaded)
                catalog = loaded
            } catch {
                if !Task.isCancelled { problem = AppModel.describe(error) }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 48, alignment: .leading)
    }

    /// Both at once: each change of the draft ends a session and asks for another check.
    private func choose(_ id: String, in catalog: ClaudeCatalog) {
        var draft = model.draft
        draft.chooseClaude(id, effort: savedEffort, from: catalog)
        if draft != model.draft { model.draft = draft }
        (savedModel, savedEffort) = (draft.claudeModel, draft.claudeEffort ?? "")
    }
}
