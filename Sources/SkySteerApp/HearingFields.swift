import SwiftUI

/// Whether a task may have GPT-6.3 Astra listen to what the Mac plays, and what pays for it: the ChatGPT plan through Codex, or a key.
struct HearingFields: View {
    @ObservedObject var model: AppModel
    @AppStorage(LiveBrainRun.hearingSetting) private var hearMac = true
    @State private var key = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Label("Hear this Mac", systemImage: "ear").font(Theme.heading)
            Spacer()
            if hearMac {
                Text(model.hearsOnTaskKey ? "OpenAI API key" : model.codex == .ready ? "ChatGPT plan" : model.checkingCodex ? "Checking…"
                     : model.hears ? "Key for sound" : "Not set up")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            Toggle("Hear this Mac", isOn: $hearMac).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(model.hasLive || model.starting)
        }
        if hearMac, !model.hearsOnTaskKey, let help = model.codex?.help {
            HStack {
                Text("\(help) to use your ChatGPT plan, or add a key.").font(Theme.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Check Again") { Task { await model.checkCodex() } }.buttonStyle(PillButtonStyle()).disabled(model.checkingCodex)
            }
        }
        // With Codex there is nothing to add. A key that is there can still be removed.
        if hearMac, !model.hearsOnTaskKey, model.codex != .ready || model.hearingKey == .saved {
            HStack(spacing: Theme.medium) {
                if model.hearingKey == .saved {
                    Label("Key for sound saved", systemImage: "checkmark.circle").font(Theme.label)
                    Spacer(minLength: 0)
                    Button("Forget Key", action: model.forgetHearingKey).buttonStyle(PillButtonStyle())
                } else {
                    SecureField("OpenAI API key for sound", text: $key,
                                prompt: Text("OpenAI API key, only for sound").foregroundStyle(Theme.textMuted))
                        .textFieldStyle(.plain).focused($focused).modifier(FieldFrame(isFocused: focused)).onSubmit(save)
                    Button(model.hearingKey == .checking ? "Checking…" : "Save", action: save).buttonStyle(PillButtonStyle())
                        .disabled(key.isEmpty || model.hearingKey == .checking)
                }
            }
            .disabled(model.hasLive || model.starting)
            if case .failed(let problem) = model.hearingKey {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.caption).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        Text(Self.explanation(onTaskKey: model.hearsOnTaskKey, codex: model.codex == .ready))
            .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        let text = key
        Task {
            await model.saveHearingKey(text)
            // The key stays in the field only while it still has to be corrected.
            if model.hearingKey == .saved { key = "" }
        }
    }

    static func explanation(onTaskKey: Bool, codex: Bool) -> String {
        "For the rare task that needs sound or video. What this Mac plays then goes to GPT-6.3 Astra, "
            + (onTaskKey ? "billed to your API key."
                : codex ? "through Codex on the ChatGPT plan you are signed in to there."
                : "billed to the key you add here: about a cent a minute, plus the answer. Nothing else uses this key.")
            + " Your microphone stays on this Mac."
    }
}
