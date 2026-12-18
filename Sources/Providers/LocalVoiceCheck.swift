import AVFoundation
import Speech

/// Explicit --check-local-voice diagnostic. Runs without a desktop, microphone,
/// network provider or input sink. Nothing except timings and counts is printed.
package enum LocalVoiceCheck {
    private final class Sample: AudioSource, @unchecked Sendable {
        let input = AsyncStream<Data>.makeStream()
        func start() throws -> AsyncStream<Data> { input.stream }
        func stop() { input.continuation.finish() }
    }

    private final class Target: SpeechTarget, @unchecked Sendable {
        private let lock = NSLock()
        private let start = Date()
        private var partials = 0, safari = -1, youtube = -1, final = -1
        private var elapsed: Int { Int(Date().timeIntervalSince(start) * 1000) }
        let speechTicket = 1
        func holdForSpeech() -> Int? { speechTicket }
        func holdAgain(ticket: Int?) -> Int? { ticket }
        func stop(_ reason: String, ticket: Int?) {}
        func heardNothing(ticket: Int?) {}
        func preview(_ text: String, ticket: Int?) {
            lock.withLock {
                partials += 1
                let phrase = text.lowercased()
                if safari < 0, phrase.hasPrefix("open safari") { safari = elapsed }
                if youtube < 0, phrase.contains("youtube") { youtube = elapsed }
            }
        }
        func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool {
            lock.withLock { final = elapsed }
            return true
        }
        var complete: Bool { lock.withLock { final >= 0 } }
        var summary: String {
            lock.withLock { "partials=\(partials) safari_ms=\(safari) youtube_ms=\(youtube) final_ms=\(final)" }
        }
    }

    @MainActor package static func run() async -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return "Speech Recognition unavailable" }
        let speech = AVSpeechSynthesizer()
        let phrase = AVSpeechUtterance(string: "Open Safari and go to YouTube and play my latest playlist.")
        phrase.voice = AVSpeechSynthesisVoice(language: "en-US")
        let converter = Converter(to: AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                                     channels: 1, interleaved: true)!)
        let (chunks, writer) = AsyncStream<Data>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            writer.finish()
        }
        speech.write(phrase) { buffer in
            guard let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return writer.finish() }
            if let data = converter.convert(buffer) { writer.yield(data) }
        }
        var pcm = Data()
        for await data in chunks { pcm.append(data) }
        withExtendedLifetime(speech) {}
        timeout.cancel()
        guard !pcm.isEmpty else { return "Speech synthesis unavailable" }
        var results = ["sample_ms=\(pcm.count / 48)"]
        for continuous in [false, true] {
            let target = Target(), audio = Sample()
            let input = VoiceInput(target: target, audio: audio, connect: { try LocalSpeech() }, onStatus: { _ in })
            do { try await input.start(continuous: continuous) } catch { return "Local recognition unavailable" }
            for start in stride(from: 0, to: pcm.count, by: 1920) {
                audio.input.continuation.yield(pcm.subdata(in: start..<min(start + 1920, pcm.count)))
                try? await Task.sleep(for: .milliseconds(40))
            }
            if continuous {
                for _ in 0..<20 {
                    audio.input.continuation.yield(Data(count: 1920))
                    try? await Task.sleep(for: .milliseconds(40))
                }
            } else { await input.finishSpeaking() }
            for _ in 0..<100 where !target.complete { try? await Task.sleep(for: .milliseconds(50)) }
            await input.abort()
            results.append((continuous ? "hands-free " : "hold ") + target.summary)
        }
        return results.joined(separator: "\n")
    }
}
