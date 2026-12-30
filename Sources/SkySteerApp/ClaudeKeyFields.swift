import Providers
import SwiftUI

/// Key, model and effort for Claude on Anthropic's own API. Shown only after the user has chosen API key over their plan.
struct ClaudeKeyFields<Check: View>: View {
    @ObservedObject var model: AppModel
    let check: Check
    @AppStorage("claudeAPIModel") private var savedModel = ""
    @AppStorage("claudeAPIEffort") private var savedEffort = ""
    @FocusState private var keyFocused: Bool

    private var usesEnvironmentKey: Bool {
        model.draft.typedKey.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            HStack(spacing: Theme.medium) {
                SecureField("Anthropic API key", text: $model.draft.claudeKey,
                            prompt: Text(usesEnvironmentKey ? "Using \(ProviderDraft.claudeEnvironmentName)" : "API key · saved in Keychain after checking")
                                .foregroundStyle(Theme.textMuted))
                    .textFieldStyle(.plain)
                    .focused($keyFocused)
                    .onAppear { keyFocused = model.draft.claudeKey.isEmpty && !usesEnvironmentKey }
                    .modifier(FieldFrame(isFocused: keyFocused))
                if model.vision != .passed { check }
            }
            if case .failed(let problem) = model.vision {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.medium) {
                label("Model")
                Picker("Claude model", selection: Binding(get: { model.draft.claudeAPIModel }, set: { id in
                    savedModel = id
                    model.draft.claudeAPIModel = id
                })) {
                    ForEach(ClaudeModel.offered) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize()
                Spacer(minLength: 0)
                if !model.draft.claudeKey.isEmpty { Button("Forget Key", action: model.forgetKey).buttonStyle(PillButtonStyle()) }
            }
            .frame(minHeight: 24)
            HStack(spacing: Theme.medium) {
                label("Effort")
                Picker("Effort", selection: Binding(get: { model.draft.claudeAPIEffort }, set: { effort in
                    savedEffort = effort
                    model.draft.claudeAPIEffort = effort
                })) {
                    ForEach(ClaudeModel.efforts, id: \.self) { Text($0 == "xhigh" ? "Extra high" : $0.capitalized).tag($0) }
                }.labelsHidden().pickerStyle(.menu).fixedSize()
                Spacer(minLength: 0)
            }
            Text("Requests go straight to Anthropic and are billed to this key, not to a Claude plan. Create one in the [Claude Console](https://platform.claude.com/settings/keys). Check Model is billed too.")
                .font(Theme.caption).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 64, alignment: .leading)
    }
}
