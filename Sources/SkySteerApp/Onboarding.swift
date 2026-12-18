import MacDesktop
import LiveBrain
import Providers
import SkySteerCore
import SwiftUI

/// First screen and Settings in one, read from top to bottom: allow, connect, choose, start. A finished step
/// folds to one line. Nothing is requested until the user chooses it.
struct ConnectView: View {
    private enum Step { case access, openAI }

    @ObservedObject var model: AppModel
    let start: () -> Void
    /// What the user has opened or folded by hand, until the step itself moves on.
    @State private var unfolded: [Step: Bool] = [:]
    /// Other was chosen, so the model field shows even while it still holds an offered model.
    @State private var typingModel = false
    @FocusState private var keyFocused: Bool
    @FocusState private var localFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: Theme.large) {
                    accessCard
                    openAICard
                    PreferencesCard(model: model)
                }
                .padding(.horizontal, Theme.edge)
                .padding(.bottom, Theme.wide)
            }
            .scrollBounceBehavior(.basedOnSize)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .frame(width: 460)
        .background(Theme.background)
        .foregroundStyle(Theme.text)
        .onChange(of: model.hasRequiredAccess) { unfolded = [:] }
        .onChange(of: model.vision == .passed) { unfolded[.openAI] = nil }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    private var header: some View {
        HStack(spacing: Theme.large) {
            VikiCloudView(mood: .resting, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Open Voice Cursor").font(Theme.title).accessibilityAddTraits(.isHeader)
                Text("Say it. Open Voice Cursor does it on your Mac.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.edge)
        .padding(.bottom, Theme.wide)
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
                Text(title).font(Theme.heading)
                Spacer()
                if !isOpen(step), let summary { Text(summary).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1) }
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
        Card {
            stepHeader(.access, "Allow Mac Access", model.hasRequiredAccess ? .done : .next(1),
                       summary: model.hasRequiredAccess ? "Allowed" : nil)
            // The microphone is optional, so the step is done without it, but it stays in view until it is allowed.
            let shown = isOpen(.access) ? Permission.allCases
                : model.hasRequiredAccess && model.permissions[.microphone] != true ? [.microphone] : []
            ForEach(shown) { permission in
                Divider().overlay(Theme.border)
                row(permission)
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
        Card {
            stepHeader(.openAI, "Connect a Model", model.vision == .passed ? .done : model.hasRequiredAccess ? .next(2) : .later(2),
                       summary: model.vision == .passed ? modelSummary : nil)
            if isOpen(.openAI) {
                Divider().overlay(Theme.border)
                VStack(alignment: .leading, spacing: Theme.medium) {
                    HStack(spacing: Theme.medium) {
                        Text("Provider").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
                        Picker("Provider", selection: $model.draft.provider) {
                            ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                        }
                        .disabled(model.accountBusy)
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 210, alignment: .leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, Theme.small)
                    if model.draft.provider == .openAI {
                        openAIFields
                    } else {
                        localFields
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var openAIFields: some View {
        HStack(spacing: Theme.medium) {
            Picker("Billing", selection: Binding(get: { model.draft.plan }, set: model.usePlan)) {
                Text("ChatGPT").tag(true)
                Text("API key").tag(false)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 155).disabled(model.accountBusy)
            if model.draft.plan {
                if model.draft.connected {
                    Button("Sign out") { model.disconnectPlan() }
                    Spacer()
                } else {
                    Button(model.accountBusy ? "Connecting…" : "Continue with ChatGPT") {
                        Task { await model.connectPlan() }
                    }.disabled(model.accountBusy)
                }
            } else {
                SecureField("API key", text: $model.draft.key,
                            prompt: Text(usesEnvironmentKey ? "Using \(ProviderDraft.environmentName)" : "API key, saved in your Keychain once checked")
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
                    Picker("Model", selection: $model.draft.model) {
                        ForEach(model.catalog, id: \.slug) { Text($0.display_name).tag($0.slug) }
                    }
                } else {
                    Text("Uses your ChatGPT allowance. Audio stays on this Mac.").font(Theme.caption)
                }
            } else {
                Text("Model").font(Theme.body).foregroundStyle(Theme.textSecondary)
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
        .padding(.leading, Theme.small)
        HStack(spacing: Theme.medium) {
            Text("Speed").font(Theme.body).foregroundStyle(Theme.textSecondary)
            Picker("Requested speed", selection: $model.draft.speed) {
                ForEach(ServiceSpeed.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).disabled(!model.canChangeEffort)
        }.padding(.leading, Theme.small)
        HStack {
            Image(systemName: "bolt.fill").foregroundStyle(model.speedMismatch ? Color.orange : Theme.textSecondary)
            Text(model.reportedSpeed.map { "Last response · " + $0 } ?? "Awaiting a response")
                .font(Theme.caption)
            Spacer()
            Text("Higher speeds may use more credits.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }.padding(.leading, Theme.small)
        if model.draft.speed == .ultrafast && !ServiceSpeed.ultraModels.contains(model.draft.model) {
            Text("Ultrafast is listed for GPT-6.2 Sol or Astra, GPT-6.1 Sol and GPT-6 Astra. Other models may fall back or fail.")
                .font(Theme.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            Text("Effort").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            // Only what this model's OpenAI page lists, so a task never sends one it rejects.
            Picker("Reasoning effort", selection: $model.draft.effort) {
                ForEach(model.draft.efforts, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: CGFloat(model.draft.efforts.count) * 64, alignment: .leading)
            .disabled(!model.canChangeEffort)
            .help("Reasoning effort for tasks. Higher is slower and more careful. Changing it ends a session.")
            Spacer(minLength: 0)
        }
        .padding(.leading, Theme.small)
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
        .padding(.leading, Theme.small)
        if case .failed(let problem) = model.vision {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: Theme.medium) {
            Text("Model").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            TextField("Model", text: $model.draft.localModel, prompt: Text("Model name on your local server").foregroundStyle(Theme.textMuted))
                .textFieldStyle(.plain)
                .focused($localFieldFocused)
                .modifier(FieldFrame(isFocused: localFieldFocused))
        }
        .padding(.leading, Theme.small)
        Text("Experimental. Typing only; voice is off with a local model.")
            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            .padding(.leading, Theme.small)
    }

    private var modelSummary: String {
        switch model.draft.provider {
        case .openAI:
            return "\(modelName) · \(model.draft.speed.label) → \(model.reportedSpeed ?? "Pending")"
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
    /// reopen Open Voice Cursor, which loses a key that has not been checked.
    private var checkButton: some View {
        Button(model.vision == .checking ? "Checking…" : "Check Model") { Task { await model.verifyModel() } }
            .buttonStyle(PillButtonStyle(kind: model.hasRequiredAccess ? .primary : .secondary))
            .keyboardShortcut(.defaultAction)
            .disabled(model.vision == .checking)
            .accessibilityHint(model.draft.provider == .openAI
                               ? "Sends a synthetic test image to OpenAI, never your screen."
                               : "Sends a synthetic test image to http://\(model.draft.destinationAddress), never your screen.")
    }

    private var usesEnvironmentKey: Bool {
        model.draft.key.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    // MARK: Start

    /// What the user agrees to stands right above the button that starts it, in every state of setup.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.large) {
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
        switch model.draft.provider {
        case .openAI:
            if model.draft.plan {
                return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Audio stays on this Mac. Screens and text go to OpenAI using your ChatGPT plan."
            }
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go to \(ProviderDraft.host), billed to your key."
        case .local:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** takes over. Your screen and words go directly to http://\(model.draft.destinationAddress) on this Mac."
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

    var body: some View {
        DisclosureGroup {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                VStack(spacing: 7) {
                    metric("Command connection", metrics.status)
                    metric("First output · latest turn", metrics.firstOutput.map { "\($0) ms" } ?? "—")
                    metric("Task time", (metrics.started.map { Int(nowMs() - $0) } ?? metrics.duration)
                        .map { String(format: "%.1f s", Double($0) / 1000) } ?? "—")
                    metric("Model turns / voice previews", "\(metrics.requests) / \(metrics.previews)")
                    metric("Locally resolved actions", "\(metrics.localActions)")
                    metric("Model turns avoided · estimate", "\(metrics.estimatedSavings)")
                    metric("Repeated actions held back", "\(metrics.repeats)")
                }
                .padding(.top, 6)
            }
            Text("Estimates count one turn per local navigation sequence or confirmed condition followed by input.")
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

    var body: some View {
        Card {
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
            if model.draft.provider == .openAI {
                HStack(spacing: Theme.medium) {
                    Text("Act while speaking").font(Theme.heading)
                    Spacer(minLength: 0)
                    Text("Shares partial text and screens").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Toggle("Act while speaking", isOn: $incrementalVoice).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                .help("Start navigation early. OpenAI can receive partial text and screen images. Audio stays on this Mac.")
                if model.draft.plan {
                    Divider()
                    HStack {
                        Label("Live Mode", systemImage: "waveform.path.ecg").font(Theme.heading)
                        Spacer()
                        Text("ChatGPT").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        Toggle("Live Mode", isOn: $liveMode).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(model.hasLive || model.starting)
                    }
                    Text(model.hasLive ? "End Execute to change modes. Voice stays on this Mac." :
                        liveMode ? "Checks screen changes and controls on this Mac. Selected screenshots and text go to ChatGPT." :
                        "Uses standard screen timing. Voice stays on this Mac.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    if liveMode { PerformanceSummary() }
                }
            }
        }
        .onChange(of: keys.down) { _, key in if choosing, let key { choose(key) } }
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

/// The key of the talk keys that is down while Open Voice Cursor has the keyboard, so setup can show that the key arrives.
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

private struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.large) { content }
            .padding(Theme.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.border))
    }
}

private struct FieldFrame: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .font(Theme.body)
            .padding(.horizontal, Theme.large)
            .frame(height: 32)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.medium))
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
                    Text(refused ? "Already on in System Settings? Quit and reopen Open Voice Cursor." : permission.purpose)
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
