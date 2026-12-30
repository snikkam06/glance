import AVFoundation
import Foundation
import Providers

/// Opt-in check that GPT-6.3 Astra hears through Codex, or with the key added for sound. What it sends is a synthesized sentence and a
/// generated picture. What it captures is a system sound, which stays on this Mac. Prints only fixed words and timings.
public enum HearingCheck {
    @MainActor public static func run(key: String?) async -> String {
        let captured = await capture()
        guard let clip = await sentence() else { return captured + "\nspeech synthesis unavailable" }
        let hearing = key.map { Hearing(key: $0, sound: SoundBuffer(), sharesTaskKey: false) }
            ?? Hearing(codex: CodexEars(), sound: SoundBuffer(), sharesTaskKey: false)
        let looks = [Hearing.Look(at: 0, dataURL: SyntheticScreen.frame().dataURL)]
        var results = [captured, "through=" + (key == nil ? "codex" : "key")]
        for (name, looks) in [("audio", []), ("video", looks)] {
            let start = nowMs()
            do {
                let answer = try await hearing.ask("What are the two code words? Reply with only them.", clip: clip, looks: looks,
                                                   task: LiveOptions(), log: nil).lowercased()
                let isRight = answer.contains("purple") && answer.contains("elephant")
                results.append("\(name)=\(isRight ? "understood" : "misheard") ms=\(Int(nowMs() - start)) clip_s=\(Int(clip.seconds.rounded()))")
            } catch {
                results.append("\(name)=failed reason=\(ProviderError.from(error).code)")
            }
        }
        return results.joined(separator: "\n")
    }

    /// Whether the capture of a session brings the sound of another process, with its time.
    @MainActor private static func capture() async -> String {
        let screen = LiveScreen {}
        do { try await screen.start(sound: true) } catch { return "capture=unavailable" }
        let start = nowMs(), player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = ["/System/Library/Sounds/Glass.aiff"]
        try? player.run()
        var heard: Double?
        while heard == nil, nowMs() < start + 5000 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            heard = screen.sound.lastAudible(since: start)
        }
        let rate = screen.sound.clip(from: start, to: nowMs()).rate
        await screen.stop()
        return heard.map { "capture=heard after_ms=\(Int($0 - start)) rate=\(rate)" } ?? "capture=silent"
    }

    @MainActor private static func sentence() async -> SoundClip? {
        let speech = AVSpeechSynthesizer(), phrase = AVSpeechUtterance(string: "The two code words are purple, and elephant.")
        phrase.voice = AVSpeechSynthesisVoice(language: "en-US")
        let (pieces, writer) = AsyncStream<SoundClip>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            writer.finish()
        }
        defer { timeout.cancel() }
        speech.write(phrase) { buffer in
            guard let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return writer.finish() }
            let count = Int(buffer.frameLength), rate = Int(buffer.format.sampleRate)
            if let values = buffer.floatChannelData?[0] {
                writer.yield(SoundClip(samples: (0..<count).map { Int16(max(-1, min(1, values[$0])) * 32767) }, rate: rate))
            } else if let values = buffer.int16ChannelData?[0] {
                writer.yield(SoundClip(samples: (0..<count).map { values[$0] }, rate: rate))
            }
        }
        var samples: [Int16] = [], rate = 0
        for await piece in pieces { (samples, rate) = (samples + piece.samples, piece.rate) }
        withExtendedLifetime(speech) {}
        return samples.isEmpty ? nil : SoundClip(samples: samples, rate: rate)
    }
}
