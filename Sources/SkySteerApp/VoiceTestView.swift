import AppKit
import MacDesktop
import Providers
import SwiftUI

/// `--test-my-voice`: the user reads commands aloud and sees what each on-device recognizer heard. Sound and words stay
/// in memory and are gone when the window closes.
@MainActor final class VoiceTest: ObservableObject {
    struct Score { var exact = 0, errors = 0, read = 0 }

    @Published private(set) var index = 0
    @Published private(set) var isRecording = false
    @Published private(set) var isReading = false
    @Published private(set) var heard: [(LocalSpeechEngine, String)] = []
    @Published private(set) var scores: [LocalSpeechEngine: Score] = [:]
    @Published private(set) var message = ""
    private let microphone = Microphone()
    private var recording: Task<Data, Never>?
    private let names = VoiceComparison.hints(SpeechHints.apps())

    var phrase: String { VoiceComparison.phrases[index] }
    var isLast: Bool { index == VoiceComparison.phrases.count - 1 }

    func toggle() async {
        if isRecording { return await stop() }
        guard await Permissions.check(.microphone, request: true) else {
            message = "Allow Glance in Microphone and Speech Recognition in System Settings."
            return
        }
        do {
            let stream = try microphone.start()
            recording = Task { var pcm = Data(); for await piece in stream { pcm.append(piece) }; return pcm }
            (isRecording, heard, message) = (true, [], "")
        } catch { message = "The microphone could not start." }
    }

    private func stop() async {
        // The last piece of sound is still on its way.
        try? await Task.sleep(for: .milliseconds(150))
        microphone.stop()
        isRecording = false
        guard let pcm = await recording?.value, pcm.count > 9600 else { message = "Nothing was recorded. Try again."; return }
        isReading = true
        for engine in LocalSpeechEngine.allCases {
            let reading = await VoiceComparison.read(pcm, engine: engine, names: names)
            heard.append((engine, reading?.text ?? "Not available"))
            guard let reading else { continue }
            let wrong = VoiceComparison.wordErrors(phrase, reading.text)
            scores[engine, default: Score()].read += 1
            scores[engine]!.errors += wrong
            if wrong == 0 { scores[engine]!.exact += 1 }
        }
        isReading = false
    }

    func next() { (index, heard) = (min(index + 1, VoiceComparison.phrases.count - 1), []) }
}

struct VoiceTestView: View {
    @StateObject private var test = VoiceTest()

    static func window() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: VoiceTestView()))
        window.title = "Test My Voice"
        CapturePrivacy.apply(to: window)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Say this (\(test.index + 1) of \(VoiceComparison.phrases.count))").foregroundStyle(.secondary)
            Text(test.phrase).font(.title2)
            HStack {
                Button(test.isRecording ? "Stop" : "Record") { Task { await test.toggle() } }
                    .keyboardShortcut(.space, modifiers: []).disabled(test.isReading || !test.heard.isEmpty)
                Button("Next") { test.next() }
                    .keyboardShortcut(.return, modifiers: []).disabled(test.isRecording || test.isReading || test.isLast)
                if test.isReading { ProgressView().controlSize(.small) }
                Text(test.message).foregroundStyle(.secondary)
            }
            Divider()
            ForEach(LocalSpeechEngine.allCases, id: \.self) { engine in
                let score = test.scores[engine]
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(engine.rawValue)  \(score?.exact ?? 0) of \(score?.read ?? 0) exact, \(score?.errors ?? 0) wrong words").font(.headline)
                    Text(test.heard.first { $0.0 == engine }?.1 ?? " ").textSelection(.enabled)
                }
            }
            Text("Space records and stops. Return goes on. Nothing you say is saved or leaves this Mac.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24).frame(width: 560)
    }
}
