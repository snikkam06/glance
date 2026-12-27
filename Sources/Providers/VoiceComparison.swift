import AVFoundation
import Speech
import SkySteerCore

/// Runs the same sound through each on-device recognizer. The sound stays in memory and nothing goes to a network.
package enum VoiceComparison {
    /// Commands with the kinds of words that are easily misheard: app names, people, labels.
    package static let phrases = [
        "Open Figma and create a new file", "Switch to Ghostty and run the tests", "Click Merge pull request",
        "Reply to Anjali and say I'll be late", "Open Xcode and build the project", "Click Deploy Staging",
        "Open Raycast", "Open Linear and assign it to Siobhan", "Open CapCut", "Open Notion and find the roadmap",
        "Scroll down and open the second link", "Make the selected paragraph shorter and keep the dates",
        "Open Safari and go to YouTube", "Copy the headings into a new TextEdit document", "Actually make it blue",
        "Close this tab and go back to Gmail", "Search for flights to Lisbon in March", "Rename the file to budget final",
        "Turn on dark mode in System Settings", "Highlight the total and draw an arrow to the tax",
        "Open Slack and message Priya", "Click Export PDF", "Add milk and eggs to my list in Reminders",
        "Play my latest playlist on Spotify", "Summarize this page", "Undo the last change",
        "Open Visual Studio Code", "Move the meeting with Kai to Thursday", "Click Show in Finder", "Stop that and open Calendar",
    ]
    /// Names in the phrases that would be on screen or in the list of apps when they are said.
    static let names = ["Figma", "Ghostty", "Merge pull request", "Anjali", "Xcode", "Deploy Staging", "Raycast", "Linear",
                        "Siobhan", "CapCut", "Notion", "Priya", "Export PDF", "Spotify", "Visual Studio Code", "Kai", "Show in Finder"]

    package struct Reading: Sendable {
        package let text: String
        let firstMs, finalMs: Double?
    }

    package static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    /// Words to change, add or remove until `heard` says what `said` does.
    package static func wordErrors(_ said: String, _ heard: String) -> Int {
        let a = words(said), b = words(heard)
        var row = Array(0...b.count)
        for i in a.indices {
            var corner = row[0]
            row[0] = i + 1
            for j in b.indices {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, corner + (a[i] == b[j] ? 0 : 1))
                corner = above
            }
        }
        return row[b.count]
    }

    /// 24 kHz mono PCM16. `paced` plays it at the speed it was said, as times mean nothing otherwise.
    package static func read(_ pcm: Data, engine: LocalSpeechEngine, names: [String], paced: Bool = false) async -> Reading? {
        guard let speech = try? LocalSpeech(engine: engine, localHints: { names }) else { return nil }
        defer { speech.close() }
        let timeout = Task { try await Task.sleep(for: .seconds(20)); speech.close() }
        defer { timeout.cancel() }
        do {
            try await speech.send(TranscriptionProtocol.sessionUpdate(model: "", serverTurns: false, prompt: nil, languages: [],
                                                                     keywords: [], simplified: true))
            _ = try await speech.receive()
            guard await speech.current == engine else { return nil }
            let started = labNow()
            let reader = Task { () async throws -> (String, TimeInterval?, TimeInterval) in
                var first: TimeInterval?
                while true {
                    let event = try JSONDecoder().decode(TranscriptionProtocol.ServerEvent.self, from: Data(await speech.receive().utf8))
                    if event.type.hasSuffix(".snapshot"), first == nil { first = labNow() }
                    if event.type.hasSuffix(".completed") || event.type.hasSuffix(".failed") { return (event.transcript ?? "", first, labNow()) }
                }
            }
            for start in stride(from: 0, to: pcm.count, by: 1920) {
                try await speech.append(pcm.subdata(in: start..<min(start + 1920, pcm.count)), id: "sample")
                if paced { try await Task.sleep(for: .milliseconds(40)) }
            }
            let released = labNow()
            try await speech.send(TranscriptionProtocol.commit)
            let (text, first, final) = try await reader.value
            return Reading(text: text, firstMs: paced ? first.map { ($0 - started) * 1000 } : nil, finalMs: paced ? (final - released) * 1000 : nil)
        } catch { return nil }
    }

    /// The names of the phrases among those of this Mac, so that a hint also has the chance to mislead.
    package static func hints(_ apps: [String]) -> [String] { LocalSpeech.merge(names, apps) }

    @MainActor package static func synthetic(names apps: [String], report: (String) -> Void) async {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return report("Speech Recognition is not allowed for this app") }
        var samples: [(String, Data)] = []
        for (index, phrase) in phrases.enumerated() {
            guard let pcm = await speak(phrase, voice: index.isMultiple(of: 2) ? "en-US" : "en-GB") else { return report("Speech synthesis unavailable") }
            samples.append((phrase, pcm))
        }
        let total = phrases.reduce(0) { $0 + words($1).count }
        for engine in LocalSpeechEngine.allCases {
            for hinted in [false, true] {
                var errors = 0, exact = 0, missed: [String] = [], first: [Double] = [], final: [Double] = []
                let given = hinted ? hints(apps) : []
                for (phrase, pcm) in samples {
                    guard let reading = await read(pcm, engine: engine, names: given) else { missed.append("  \(phrase) => nothing"); errors += words(phrase).count; continue }
                    let wrong = wordErrors(phrase, reading.text)
                    errors += wrong
                    if wrong == 0 { exact += 1 } else { missed.append("  \(phrase) => \(reading.text)") }
                }
                if hinted {
                    for (_, pcm) in samples.prefix(4) {
                        guard let reading = await read(pcm, engine: engine, names: given, paced: true) else { continue }
                        if let ms = reading.firstMs { first.append(ms) }
                        if let ms = reading.finalMs { final.append(ms) }
                    }
                }
                func median(_ values: [Double]) -> String { values.isEmpty ? "-" : String(Int(values.sorted()[values.count / 2])) }
                report("\(engine.rawValue) hints=\(hinted) exact=\(exact)/\(samples.count) word_errors=\(errors)/\(total) first_ms=\(median(first)) final_ms=\(median(final))")
                missed.forEach(report)
            }
        }
    }

    @MainActor static func speak(_ text: String, voice: String) async -> Data? {
        let speech = AVSpeechSynthesizer(), phrase = AVSpeechUtterance(string: text)
        phrase.voice = AVSpeechSynthesisVoice(language: voice)
        let converter = Converter(to: AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!)
        let (chunks, writer) = AsyncStream<Data>.makeStream()
        speech.write(phrase) { buffer in
            guard let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return writer.finish() }
            if let data = converter.convert(buffer) { writer.yield(data) }
        }
        // Not every voice says when it is done. It makes sound far faster than it is heard, so a pause is the end.
        var end = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { writer.finish() } }
        var pcm = Data()
        for await data in chunks {
            pcm.append(data)
            end.cancel()
            end = Task { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { writer.finish() } }
        }
        withExtendedLifetime(speech) {}
        end.cancel()
        return pcm.isEmpty ? nil : pcm
    }
}
