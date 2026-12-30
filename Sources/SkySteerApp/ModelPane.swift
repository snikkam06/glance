import LiveBrain
import Providers
import SkySteerCore
import SwiftUI

/// Who answers: the provider, the account and how hard the model works, then the check that proves it can see.
struct ModelPane: View {
    @ObservedObject var model: AppModel
    @AppStorage("geminiModel") private var savedGemini = ""
    @AppStorage("geminiThinking") private var savedThinking = ""
    @State private var gemini: GeminiCatalog?
    @State private var geminiError: String?
    @State private var refreshGemini = 0
    /// Other was chosen, so the model field shows even while it still holds an offered model.
    @State private var typingModel = false
    @FocusState private var keyFocused: Bool
    @FocusState private var localFieldFocused: Bool

    var body: some View {
        PaneHeader("Connect a Model", "Choose who reads your screen and decides what to do, then check that it works.")
        if model.vision == .passed {
            Label("Model checked and ready.", systemImage: "checkmark.circle.fill")
                .font(Theme.label).foregroundStyle(Theme.success)
        }
        SettingsCard {
            HStack(spacing: Theme.medium) {
                fieldLabel("Provider")
                Picker("Provider", selection: $model.draft.provider) {
                    ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                }
                .disabled(model.accountBusy)
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
                if model.draft.provider == .openAI {
                    Picker("Billing", selection: Binding(get: { model.draft.plan }, set: model.usePlan)) {
                        Text("ChatGPT").tag(true)
                        Text("API key").tag(false)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 160).disabled(model.accountBusy)
                } else if model.draft.provider == .claude {
                    Picker("Billing", selection: Binding(get: { model.draft.claudeKeyed }, set: model.useClaudeKey)) {
                        Text("Plan").tag(false)
                        Text("API key").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 160)
                }
            }
            Divider()
            switch model.draft.provider {
            case .openAI: openAIFields
            case .local: localFields
            case .claude:
                if model.draft.claudeKeyed { ClaudeKeyFields(model: model, check: checkButton) }
                else { ClaudeFields(model: model, check: checkButton) }
            case .antigravity:
                geminiFields
                if case .failed(let problem) = model.vision {
                    Text(problem).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
                }
                Text("Install [Antigravity CLI](https://antigravity.google/docs/cli/) and run `agy acp --login` with your Google account. Check Model uses your quota. Antigravity can save text and images locally even with Glance recording off.")
                    .font(Theme.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var geminiFields: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            HStack {
                if let gemini {
                    fieldLabel("Model")
                    Picker("Gemini model", selection: Binding(get: { gemini.model }, set: { id in
                        guard id != gemini.model else { return }
                        savedGemini = id
                        model.draft.geminiModel = id
                        refreshGemini += 1
                    })) {
                        ForEach(gemini.models) { Text($0.name).tag($0.id) }
                    }.labelsHidden()
                } else if let geminiError {
                    Text(geminiError).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Loading Gemini models…").font(Theme.caption)
                }
                Spacer(minLength: 0)
                Button { refreshGemini += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh Gemini models").accessibilityLabel("Refresh Gemini models")
                if gemini != nil && model.vision != .passed { checkButton }
            }
            if let gemini, !gemini.levels.isEmpty {
                HStack {
                    Text("Thinking").font(Theme.body).foregroundStyle(Theme.textSecondary)
                    Picker("Thinking level", selection: Binding(get: { model.draft.geminiThinking ?? "" }, set: { level in
                        savedThinking = level
                        model.draft.geminiThinking = level
                    })) {
                        ForEach(gemini.levels) { Text($0.name).tag($0.id) }
                    }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
                }
            }
        }
        .task(id: refreshGemini) {
            gemini = nil
            geminiError = nil
            do {
                let catalog = try await GeminiCatalog.load(model: savedGemini.isEmpty ? nil : savedGemini)
                try Task.checkCancellation()
                guard model.draft.provider == .antigravity else { return }
                var draft = model.draft
                draft.geminiModel = catalog.model
                draft.geminiThinking = catalog.levels.contains { $0.id == savedThinking } ? savedThinking : catalog.thinking
                model.draft = draft
                savedGemini = catalog.model
                savedThinking = draft.geminiThinking ?? ""
                gemini = catalog
            } catch {
                if !Task.isCancelled { geminiError = AppModel.describe(error) }
            }
        }
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 64, alignment: .leading)
    }

    @ViewBuilder
    private var openAIFields: some View {
        HStack(spacing: Theme.medium) {
            if model.draft.plan {
                if model.draft.connected {
                    Label("ChatGPT connected", systemImage: "checkmark.circle").font(Theme.label)
                    Button("Sign out") { model.disconnectPlan() }.buttonStyle(PillButtonStyle())
                    Spacer()
                } else {
                    Button(model.accountBusy ? "Connecting…" : "Continue with ChatGPT") {
                        Task { await model.connectPlan() }
                    }.buttonStyle(PillButtonStyle(kind: .primary, wide: true)).disabled(model.accountBusy)
                }
            } else {
                SecureField("API key", text: $model.draft.key,
                            prompt: Text(usesEnvironmentKey ? "Using \(ProviderDraft.environmentName)" : "API key · saved in Keychain after checking")
                                .foregroundStyle(Theme.textMuted))
                    .textFieldStyle(.plain)
                    .focused($keyFocused)
                    .onAppear { keyFocused = model.draft.key.isEmpty && !usesEnvironmentKey }
                    .modifier(FieldFrame(isFocused: keyFocused))
            }
            if model.vision != .passed && (!model.draft.plan || model.draft.connected) { checkButton }
        }
        if case .failed(let problem) = model.vision {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            if model.draft.plan {
                if model.draft.connected {
                    fieldLabel("Model")
                    Picker("Model", selection: $model.draft.model) {
                        ForEach(model.catalog, id: \.slug) { Text($0.display_name).tag($0.slug) }
                    }.labelsHidden()
                } else {
                    Text("Uses your ChatGPT allowance. Audio stays on this Mac.").font(Theme.caption)
                }
            } else {
                fieldLabel("Model")
                Picker("Model", selection: modelChoice) {
                    ForEach(OpenAIModel.offered) { Text($0.name).tag($0.id) }
                    Divider()
                    Text("Other…").tag(Self.otherModel)
                }
                .labelsHidden()
                .fixedSize()
                if typesModel {
                    TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
                        .textFieldStyle(.plain).font(Theme.body)
                }
                Spacer(minLength: 0)
                if !model.draft.key.isEmpty { Button("Forget Key", action: model.forgetKey).buttonStyle(PillButtonStyle()) }
            }
        }
        .frame(minHeight: 24)
        HStack(spacing: Theme.medium) {
            fieldLabel("Speed")
            Picker("Requested speed", selection: $model.draft.speed) {
                ForEach(ServiceSpeed.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).disabled(!model.canChangeEffort)
        }
        HStack {
            Image(systemName: "bolt.fill").foregroundStyle(model.speedMismatch ? Theme.warning : Theme.textSecondary)
            Text(model.reportedSpeed.map { "Last response · " + $0 } ?? "Awaiting a response")
                .font(Theme.caption)
            Spacer()
            Text("Higher speeds may use more credits.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        if model.draft.speed == .ultrafast && !ServiceSpeed.ultraModels.contains(model.draft.model) {
            Text("Ultrafast is listed for GPT-6.2 Sol or Astra, GPT-6.1 Sol and GPT-6 Astra. Other models may fall back or fail.")
                .font(Theme.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            fieldLabel("Effort")
            // Only what this model's OpenAI page lists, so a task never sends one it rejects.
            Picker("Reasoning effort", selection: $model.draft.effort) {
                ForEach(model.draft.efforts, id: \.self) { Text($0.rawValue == "xhigh" ? "Extra high" : $0.rawValue.capitalized).tag($0) }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .disabled(!model.canChangeEffort)
            .help("Reasoning effort for tasks. Higher is slower and more careful. Changing it ends a session.")
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var localFields: some View {
        HStack(spacing: Theme.medium) {
            Text("http://127.0.0.1:").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            TextField("Port", text: $model.draft.localPort, prompt: Text(String(ModelProvider.defaultLocalPort)).foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .frame(width: 72)
                .modifier(FieldFrame(isFocused: false))
            Spacer(minLength: 0)
            if model.vision != .passed { checkButton }
        }
        if case .failed(let problem) = model.vision {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            fieldLabel("Model")
            TextField("Model", text: $model.draft.localModel, prompt: Text("Model name on your local server").foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($localFieldFocused)
                .modifier(FieldFrame(isFocused: localFieldFocused))
        }
        Text("Experimental. Local models support typed tasks only.")
            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
    }

    private static let otherModel = "other"

    private var typesModel: Bool { typingModel || !OpenAIModel.offered.contains { $0.id == model.draft.model } }

    private var modelName: String { OpenAIModel.offered.first { $0.id == model.draft.model }?.name ?? model.draft.model }

    /// An offered model by name, or Other, which shows the field and keeps the name until it is edited.
    private var modelChoice: Binding<String> {
        Binding(get: { typesModel ? Self.otherModel : model.draft.model },
                set: { choice in
                    typingModel = choice == Self.otherModel
                    if !typingModel { model.draft.model = choice }
                })
    }

    /// Return checks the model. While Mac access is still to be allowed the button is not the one that stands out: macOS may
    /// reopen Glance, which loses a key that has not been checked.
    private var checkButton: some View {
        Button(model.vision == .checking ? "Checking…" : "Check Model") { Task { await model.verifyModel() } }
            .buttonStyle(PillButtonStyle(kind: model.hasRequiredAccess ? .primary : .secondary))
            .keyboardShortcut(.defaultAction)
            .disabled(model.vision == .checking)
            .accessibilityHint(model.draft.provider == .openAI
                               ? "Sends a synthetic test image to OpenAI, never your screen."
                               : model.draft.provider.usesAgentCLI ? "Sends a synthetic test image to \(model.draft.provider.company), never your screen."
                               : "Sends a synthetic test image to http://\(model.draft.destinationAddress), never your screen.")
    }

    private var usesEnvironmentKey: Bool {
        model.draft.key.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }
}
