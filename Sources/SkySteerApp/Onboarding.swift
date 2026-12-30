import MacDesktop
import LiveBrain
import Providers
import SkySteerCore
import SwiftUI

/// First screen and Settings in one, read from top to bottom: allow, connect, choose, start. A finished step
/// folds to one line. Nothing is requested until the user chooses it.
struct ConnectView: View {
    private enum Step { case access, openAI }

    @StateObject private var colors = VisiColors()
    @ObservedObject var model: AppModel
    let start: () -> Void
    /// What the user has opened or folded by hand, until the step itself moves on.
    @State private var unfolded: [Step: Bool] = [:]
    /// Other was chosen, so the model field shows even while it still holds an offered model.
    @AppStorage("geminiModel") private var savedGemini = ""
    @AppStorage("geminiThinking") private var savedThinking = ""
    @State private var gemini: GeminiCatalog?
    @State private var geminiError: String?
    @State private var refreshGemini = 0
    @State private var typingModel = false
    @AppStorage(LiveBrainRun.hearingSetting) private var hearMac = true
    @State private var preview: VisiState.Preview?
    @FocusState private var keyFocused: Bool
    @FocusState private var localFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 0) {
                    accessCard
                    Divider()
                    openAICard
                    Divider()
                    PreferencesCard(model: model)
                }
                .padding(.horizontal, Theme.edge)
                .padding(.bottom, Theme.small)
            }
            .scrollBounceBehavior(.basedOnSize)
            // Where sound goes makes the footer a line longer.
            .frame(maxHeight: hearMac && model.hears && !model.hearsOnTaskKey ? 460 : 480)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .frame(width: 460)
        .background(Theme.background)
        .modifier(VisiTheme(colors: colors))
        .foregroundStyle(Theme.text)
        .onChange(of: model.hasRequiredAccess) { unfolded = [:] }
        .onChange(of: model.vision == .passed) { unfolded[.openAI] = nil }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("Glance").font(Theme.title).tracking(-0.4).accessibilityAddTraits(.isHeader)
                Text(setupStatus).font(Theme.body).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            VisiAvatar(activity: model.vision == .checking || model.starting ? .thinking : .resting,
                       size: 72, preview: preview)
                .shadow(color: .black.opacity(0.16), radius: 6, y: 5)
                .contentShape(Rectangle())
                .contextMenu { VisiPreviewMenu(preview: $preview) }
                .help("Right-click to preview Visi expressions and gestures")
                .accessibilityLabel("Preview Visi")
                .expireVisiPreview($preview)
        }
        .padding(.horizontal, Theme.edge)
        .padding(.top, 5)
        .padding(.bottom, 6)
        .background(WaveBackdrop())
    }

    private var setupStatus: String {
        if model.hasLive, let app = model.selectedApplication {
            return "Working in \(app.localizedName ?? "the selected app"). Press Esc to pause."
        }
        if model.hasLive { return "Execute is on. Press Esc to pause." }
        if model.starting { return "Starting Execute…" }
        if !model.hasRequiredAccess { return "Choose what the app can access." }
        if model.vision == .checking { return "Checking your model…" }
        if model.vision != .passed { return model.draft.connected ? "Check your model to finish setup." : "Connect a model to control your Mac." }
        return model.supportsVoice ? "Ready for spoken and typed tasks." : "Ready for typed tasks."
    }

    // MARK: Steps

    private func isOpen(_ step: Step) -> Bool {
        if let chosen = unfolded[step] { return chosen }
        switch step {
        // Unknown for a moment after launch. Opening then would make the window jump for everyone who is done.
        case .access: return !model.permissions.isEmpty && !model.hasRequiredAccess
        case .openAI: return model.hasRequiredAccess && model.vision != .passed
        }
    }

    private func stepHeader(_ step: Step, _ title: String, _ mark: StepMark.State, summary: String?) -> some View {
        Button { unfolded[step] = !isOpen(step) } label: {
            HStack(spacing: Theme.medium) {
                StepMark(state: mark)
                Text(title).font(Theme.heading).fixedSize()
                Spacer(minLength: 0)
                if !isOpen(step), let summary {
                    Text(summary).font(Theme.body)
                        .foregroundStyle(step == .openAI && model.speedMismatch ? Theme.warning : Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle).help(summary)
                }
                Image(systemName: isOpen(step) ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(mark.spoken)
        .accessibilityHint(isOpen(step) ? "Folds this step." : "Opens this step.")
    }

    private var accessCard: some View {
        SettingsSection {
            stepHeader(.access, "Allow Mac Access", model.hasRequiredAccess ? .done : .next(1),
                       summary: model.hasRequiredAccess ? "Allowed" : nil)
            // The microphone is optional, so the step is done without it, but it stays in view until it is allowed.
            let shown = isOpen(.access) ? Permission.allCases
                : model.hasRequiredAccess && model.permissions[.microphone] != true ? [.microphone] : []
            ForEach(shown) { permission in
                row(permission).padding(.leading, 1).padding(.top, 4)
            }
        }
    }

    private func row(_ permission: Permission) -> some View {
        PermissionRow(permission: permission,
                      isNext: permission == Permission.required.first { model.permissions[$0] != true },
                      granted: model.permissions[permission], refused: model.wasRefused(permission),
                      ask: { Task { await model.check(permission, request: true) } },
                      open: { model.openSettings(for: permission) })
    }

    private var openAICard: some View {
        SettingsSection {
            stepHeader(.openAI, "Connect a Model", model.vision == .passed ? .done : model.hasRequiredAccess ? .next(2) : .later(2),
                       summary: model.vision == .passed ? modelSummary : nil)
            if isOpen(.openAI) {
                Divider().overlay(Theme.border)
                VStack(alignment: .leading, spacing: Theme.medium) {
                    HStack(spacing: Theme.medium) {
                        fieldLabel("Provider")
                        Picker("Provider", selection: $model.draft.provider) {
                            ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                        }
                        .disabled(model.accountBusy)
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 187, alignment: .leading)
                        Spacer(minLength: 0)
                        if model.draft.provider == .openAI {
                            Picker("Billing", selection: Binding(get: { model.draft.plan }, set: model.usePlan)) {
                                Text("ChatGPT").tag(true)
                                Text("API key").tag(false)
                            }
                            .labelsHidden().pickerStyle(.segmented).frame(width: 148).disabled(model.accountBusy)
                        } else if model.draft.provider == .claude {
                            Picker("Billing", selection: Binding(get: { model.draft.claudeKeyed }, set: model.useClaudeKey)) {
                                Text("Plan").tag(false)
                                Text("API key").tag(true)
                            }
                            .labelsHidden().pickerStyle(.segmented).frame(width: 148)
                        }
                    }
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
        Text(label).font(Theme.body).foregroundStyle(Theme.textSecondary).frame(width: 48, alignment: .leading)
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
                    Text("Uses your ChatGPT allowance. Your voice stays on this Mac.").font(Theme.caption)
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

    private var modelSummary: String {
        switch model.draft.provider {
        case .openAI:
            return "\(modelName) · \(model.draft.speed.label) → \(model.reportedSpeed ?? "Pending")"
        case .antigravity:
            let name = gemini?.models.first { $0.id == model.draft.geminiModel }?.name ?? model.draft.geminiModel
            let level = gemini?.levels.first { $0.id == model.draft.geminiThinking }?.name ?? model.draft.geminiThinking
            return [name, level].compactMap { $0 }.joined(separator: " · ")
        case .claude:
            if model.draft.claudeKeyed {
                let id = model.draft.claudeAPIModel
                return "\(ClaudeModel.offered.first { $0.id == id }?.name ?? id) · \(model.draft.claudeAPIEffort.capitalized) · API key"
            }
            return [model.draft.claudeModel.capitalized, model.draft.claudeEffort?.capitalized].compactMap { $0 }.joined(separator: " · ")
        case .local:
            let name = model.draft.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Local · \(name.isEmpty ? model.draft.destinationAddress : name)"
        }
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

    // MARK: Start

    /// What the user agrees to stands right above the button that starts it, in every state of setup.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.large) {
            if let app = model.selectedApplication, !model.hasLive, model.vision == .passed {
                Label("Move \(app.localizedName ?? "the selected app") to a temporary display until End Session.",
                      systemImage: "rectangle.on.rectangle")
                    .font(Theme.label).fixedSize(horizontal: false, vertical: true)
            }
            Text(footerDisclosure)
                .font(Theme.body).foregroundStyle(Theme.textSecondary).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle.fill").font(Theme.body).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.hasLive {
                Button("End Session", action: model.endSession).buttonStyle(PillButtonStyle(wide: true))
            } else {
                // Never the default button: Return alone must not start real input.
                Button(model.starting ? "Starting…" : "Start Now", action: start)
                    .buttonStyle(PillButtonStyle(kind: .primary, wide: true))
                    .disabled(!model.canStart)
            }
        }
        .padding(.horizontal, Theme.edge)
        .padding(.vertical, Theme.large)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
    }

    private var footerDisclosure: LocalizedStringKey {
        let images = model.selectedApplication == nil ? "Screen images" : "Images of the selected app"
        // Whoever starts Execute has to know that sound can leave the Mac, and to whom.
        let hears = hearMac && model.hears
        let sound = !hears ? "" : model.hearsOnTaskKey ? " If a task needs sound, what this Mac plays goes there too."
            : model.codex == .ready ? " If a task needs sound, what this Mac plays goes to OpenAI through Codex."
            : " If a task needs sound, what this Mac plays goes to OpenAI on your key for sound."
        switch model.draft.provider {
        case .openAI:
            if model.draft.plan {
                return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. Your voice stays on this Mac. \(images) and text go to OpenAI using your ChatGPT plan.\(sound)"
            }
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. \(images) and text go to \(ProviderDraft.host), billed to your key.\(sound)"
        case .antigravity:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Your voice stays on this Mac. \(images) and text go to Google and may be saved in Antigravity history.\(sound)"
        case .claude:
            if model.draft.claudeKeyed {
                return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Your voice stays on this Mac. \(images) and text go to \(model.draft.destinationAddress), billed to your key.\(sound)"
            }
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Your voice stays on this Mac. \(images) and text go to Anthropic through Claude Code, using your Claude plan.\(sound)"
        case .local:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. \(images) and text go directly to http://\(model.draft.destinationAddress) on this Mac."
        }
    }

}

private struct PerformanceSummary: View {
    @ObservedObject private var metrics = LivePerformance.shared

    private func metric(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            Spacer()
            Text(value).font(Theme.label).monospacedDigit()
        }
    }

    /// Of a provider that runs as a process on this Mac.
    @ViewBuilder private func connection(_ stats: TransportStats) -> some View {
        let ms = { (value: Double?) in value.map { "\(Int($0.rounded()))" } ?? "—" }
        Divider()
        metric("Process / handshake / session", "\(ms(stats.processMs)) / \(ms(stats.initializeMs)) / \(ms(stats.sessionMs)) ms")
        metric("Encode / send · latest turn", "\(ms(stats.encodeMs)) / \(ms(stats.dispatchMs)) ms")
        metric("Requests on an open connection", "\(stats.reused) of \(stats.requests)")
        metric("Launches / recoveries", "\(stats.launches) / \(stats.recoveries)")
        metric("Output speed · latest turn", stats.tokensPerSecond.map { String(format: "%.0f tokens/s", $0) } ?? "—")
    }

    var body: some View {
        DisclosureGroup {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                VStack(spacing: 7) {
                    metric("Command connection", metrics.status)
                    metric("First action", metrics.firstAction.map {
                        if $0 < 0 { return "\(-$0) ms before final" }
                        return $0 == 0 ? "<1 ms" : "\($0) ms"
                    } ?? "—")
                    metric("First output · latest turn", metrics.firstOutput.map { "\($0) ms" } ?? "—")
                    metric("First command · latest turn", metrics.firstCommand.map { "\($0) ms" } ?? "—")
                    metric("Between actions · median", metrics.betweenActions.map { "\($0) ms" } ?? "—")
                    metric("Screen capture and encoding", metrics.picture.map { "\($0) ms" } ?? "—")
                    metric("Task time", (metrics.started.map { Int(nowMs() - $0) } ?? metrics.duration)
                        .map { String(format: "%.1f s", Double($0) / 1000) } ?? "—")
                    metric("Model turns / voice previews", "\(metrics.requests) / \(metrics.previews)")
                    metric("Requested effort · latest turn", metrics.requestedEffort?.capitalized ?? "—")
                    metric("Planning / review turns", "\(metrics.planningTurns) / \(metrics.reviewTurns)")
                    metric("Locally resolved actions", "\(metrics.localActions)")
                    metric("Model turns avoided · estimate", "\(metrics.estimatedSavings)")
                    metric("Repeated actions held back", "\(metrics.repeats)")
                    if let stats = metrics.connectionStats { connection(stats) }
                }
                .padding(.top, 6)
            }
            Text("First action measures time from Send or the final transcript until input goes out. Estimates count one turn per local navigation sequence or confirmed condition followed by input.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        } label: {
            Text("Live Performance").font(Theme.label)
        }
    }
}

/// The talk key, always in view.
struct PreferencesCard: View {
    @ObservedObject var model: AppModel
    @StateObject private var keys = HeldKeys()
    @State var choosing = false
    @AppStorage("incrementalVoice") private var incrementalVoice = true
    @AppStorage("liveMode") private var liveMode = true
    @AppStorage("adaptiveReasoning") private var adaptiveReasoning = false
    @AppStorage("alignMenuPointer") private var alignMenuPointer = true
    @AppStorage("followMacPointer") private var followMacPointer = false
    @AppStorage(CompatibilitySettings.screenCaptureKey) private var hideFromScreenCapture = false
    @AppStorage(CompatibilitySettings.pointerSpeedKey) private var pointerSpeed = CompatibilitySettings.defaultPointerSpeed
    @AppStorage(CompatibilitySettings.typingWPMKey) private var typingWPM = CompatibilitySettings.defaultWPM
    @AppStorage(CompatibilitySettings.inputTimingKey) private var naturalInputTiming = false
    @AppStorage(CompatibilitySettings.hideCursorDuringLiveSessionKey) private var hideCursorDuringLiveSession = false

    var body: some View {
        SettingsSection {
            row("Talk Key", "Hold to talk. Press twice for hands-free.") {
                Button { choosing.toggle() } label: {
                    HStack(spacing: 6) {
                        Keycap(key: model.talkKey, isDown: keys.down == model.talkKey)
                        Text(choosing ? "Cancel" : "Change").font(Theme.label).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk key: \(model.talkKey.name)")
                .accessibilityHint("Opens the choice of keys.")
            }
            if choosing { choices }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: Theme.medium) {
                        Label("Hide from screen capture", systemImage: "eye.slash").font(Theme.heading)
                        Spacer(minLength: 0)
                        Toggle("Hide Glance from screen capture", isOn: $hideFromScreenCapture)
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Text("Where macOS supports it, Glance's windows and its menu-bar icon during Execute stay out of screen shares and recordings. Some ScreenCaptureKit apps may still include them.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    HStack(spacing: Theme.medium) {
                        Label("Natural input timing", systemImage: "keyboard").font(Theme.heading)
                        Spacer(minLength: 0)
                        Toggle("Natural input timing", isOn: $naturalInputTiming)
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    if naturalInputTiming {
                        Stepper(value: $typingWPM, in: CompatibilitySettings.typingRange, step: 5) {
                            Text("Typing speed · \(CompatibilitySettings.boundedWPM(typingWPM)) WPM")
                                .font(Theme.label).monospacedDigit()
                        }
                        .accessibilityHint("Adjust the target words per minute in steps of five.")
                        let speed = CompatibilitySettings.boundedPointerSpeed(pointerSpeed)
                        HStack(spacing: Theme.medium) {
                            Text("Pointer speed").font(Theme.label)
                            Slider(value: Binding(get: { speed }, set: { pointerSpeed = $0 }),
                                   in: CompatibilitySettings.pointerSpeedRange, step: 10)
                                .controlSize(.small)
                                .accessibilityLabel("Pointer speed")
                                .accessibilityValue("\(Int(speed.rounded())) percent")
                            Text("\(Int(speed.rounded()))%")
                                .font(Theme.label).monospacedDigit()
                                .frame(width: 48, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        .help("Adjust travel speed before Full Desktop clicks. 100% is the default.")
                    }
                    Text("Types one character at a time without using the clipboard and holds clicks briefly. In Full Desktop, foreground clicks move the Mac pointer.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Text("Press ⌃⌥⌘H anywhere to hide or restore all Glance overlays instantly.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, Theme.small)
            } label: {
                Label("Screen capture & input", systemImage: "eye.slash").font(Theme.heading)
            }
            if model.vision == .passed {
                controlTarget
                HStack(spacing: Theme.medium) {
                    Text("Pointer animation").font(Theme.heading)
                    Spacer(minLength: 0)
                    Toggle("Pointer animation", isOn: Binding(
                        get: { !hideCursorDuringLiveSession },
                        set: { hideCursorDuringLiveSession = !$0 }
                    )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                .help("Show Glance’s animated pointer during Execute. This does not change the Mac pointer or where clicks go.")
                if model.hasLive, model.selectedApplication != nil {
                    DisclosureGroup("App preview") {
                        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                            if let data = model.appPreview, let image = NSImage(data: data) {
                                Image(nsImage: image)
                                    .resizable().scaledToFit()
                                    .frame(maxHeight: 230)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .accessibilityLabel("Read-only view of the selected app")
                            } else {
                                Text("Waiting for the app window…").font(Theme.caption)
                            }
                        }
                        .padding(.top, Theme.small)
                    }
                    .font(Theme.label)
                }
            }
            if model.draft.provider != .local {
                HStack(spacing: Theme.medium) {
                    Text("Act while speaking").font(Theme.heading)
                    Spacer(minLength: 0)
                    Text("Shares partial text and screens").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Toggle("Act while speaking", isOn: $incrementalVoice).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                .help("Start navigation early. \(model.draft.provider.company) can receive partial text and screen images. Your voice stays on this Mac.")
                if model.draft.offersLiveMode {
                    Divider()
                    HStack {
                        Label("Live Mode", systemImage: "waveform.path.ecg").font(Theme.heading)
                        Spacer()
                        Text(model.draft.service).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        Toggle("Live Mode", isOn: $liveMode).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(model.hasLive || model.starting)
                    }
                    Text(model.hasLive ? "End Execute to change modes. Voice stays on this Mac." :
                        liveMode ? "Checks screen changes and controls on this Mac. Selected screenshots and text go to \(model.draft.service)." :
                        "Uses standard screen timing. Voice stays on this Mac.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    if liveMode { PerformanceSummary() }
                }
                // Like the other choices for Execute, so that connecting a model stays short.
                if model.vision == .passed {
                    Divider()
                    HearingFields(model: model)
                }
                if model.draft.provider == .openAI, model.draft.plan {
                    Divider()
                    HStack {
                        Label("Adaptive reasoning", systemImage: "brain").font(Theme.heading)
                        Spacer()
                        Toggle("Adaptive reasoning", isOn: $adaptiveReasoning)
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(model.hasLive || model.starting)
                    }
                    Text("Simple actions use your selected effort. Complex tasks can use extra ChatGPT requests for planning and review.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: keys.down) { _, key in if choosing, let key { choose(key) } }
        .onChange(of: hideFromScreenCapture) { _, enabled in
            CapturePrivacy.setMonitoring(enabled)
            CapturePrivacy.refresh()
        }
    }

    @State private var apps: [NSRunningApplication] = []

    private var controlTarget: some View {
        let workspace = NSWorkspace.shared.notificationCenter
        let selected = model.selectedApplication
        let name = selected.map { $0.localizedName ?? "Unavailable app" } ?? "Full Desktop"
        return row("Work in", selected == nil
                   ? "Choose one app to keep using your mouse and keyboard elsewhere."
                   : "Moves this app’s windows to a temporary display until End Session.") {
            Menu {
                Button { model.selectApplication(nil) } label: {
                    if selected == nil { Label("Full Desktop", systemImage: "checkmark") }
                    else { Text("Full Desktop") }
                }
                if selected == nil {
                    Toggle("Use Mac pointer for desktop menus", isOn: $alignMenuPointer)
                    Toggle("Follow my pointer between tasks", isOn: $followMacPointer)
                        .disabled(hideCursorDuringLiveSession)
                }
                Section("Independent control") {
                    ForEach(apps, id: \.processIdentifier) { app in
                        let title = app.localizedName ?? "Unavailable app"
                        let duplicate = apps.filter { $0.localizedName == title }.count > 1
                        let label = duplicate ? "\(title) (\(app.processIdentifier))" : title
                        Button { model.selectApplication(app) } label: {
                            if selected == app { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                    }
                    if apps.isEmpty { Text("Open an app to choose it here") }
                }
            } label: { Text(name).lineLimit(1).truncationMode(.middle) }
            .frame(width: 156)
            .accessibilityLabel("Work in \(name)")
            .disabled(model.hasLive || model.starting)
            .onAppear { apps = model.applications }
            .onReceive(workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)
                .merge(with: workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification),
                       workspace.publisher(for: NSWorkspace.didHideApplicationNotification),
                       workspace.publisher(for: NSWorkspace.didUnhideApplicationNotification))) { _ in
                apps = model.applications
            }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            Text("Press the key you want, or click it. Pick one no other app uses.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 6) {
                ForEach(TalkKey.allCases, id: \.self) { key in
                    Button { choose(key) } label: { Keycap(key: key, isDown: key == model.talkKey) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == model.talkKey ? .isSelected : [])
                }
            }
        }
        .padding(Theme.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.cardRadius - 4))
    }

    private func choose(_ key: TalkKey) {
        model.talkKey = key
        choosing = false
    }

    private func row(_ title: String, _ text: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: Theme.large) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.heading)
                Text(text).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            control()
        }
    }
}

/// The key of the talk keys that is down while Glance has the keyboard, so setup can show that the key arrives.
/// Sees nothing typed into other apps, and needs no permission.
@MainActor private final class HeldKeys: ObservableObject {
    @Published private(set) var down: TalkKey?
    private var monitor: Any?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), code = Int64(event.keyCode)
            let key = TalkKey.allCases.first { $0.keyCode == code && $0.isDown(flags) }
            MainActor.assumeIsolated { self?.down = key }
            return event
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

private struct SettingsSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) { content }
            .padding(.vertical, Theme.large)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FieldFrame: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .font(Theme.body)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.medium))
            .overlay(RoundedRectangle(cornerRadius: Theme.medium).strokeBorder(isFocused ? Theme.accent : Theme.border))
    }
}

/// A numbered dot that turns into a check.
struct StepMark: View {
    enum State: Equatable {
        case done, next(Int), later(Int)

        var spoken: String {
            switch self {
            case .done: return "Done"
            case .next: return "Next step"
            case .later: return "Not done yet"
            }
        }
    }

    let state: State

    var body: some View {
        Group {
            switch state {
            case .done: Image(systemName: "checkmark").foregroundStyle(Color.white).frame(width: 20, height: 20).background(Theme.success, in: Circle())
            case .next(let step): Text("\(step)").foregroundStyle(Theme.onPrimary).frame(width: 20, height: 20).background(Theme.primary, in: Circle())
            case .later(let step): Text("\(step)").foregroundStyle(Theme.textSecondary).frame(width: 20, height: 20).background(Theme.fill, in: Circle())
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .accessibilityHidden(true)
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    /// The one to allow now.
    var isNext = false
    let granted: Bool?
    let refused: Bool
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(spacing: Theme.medium) {
            Image(systemName: permission.symbol).foregroundStyle(Theme.textSecondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(Theme.label)
                if granted != true {
                    Text(refused ? "Already on in System Settings? Quit and reopen Glance." : permission.purpose)
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer(minLength: 0)
            if granted == true {
                Image(systemName: "checkmark").font(Theme.label).foregroundStyle(Theme.success).accessibilityHidden(true)
            } else {
                Button(refused ? "Open Settings" : "Allow", action: refused ? open : ask)
                    .buttonStyle(PillButtonStyle(kind: isNext ? .primary : .secondary))
                    .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
            }
        }
    }
}
