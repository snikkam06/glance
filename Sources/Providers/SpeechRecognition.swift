import AVFoundation
import Speech

/// Which of Apple's on-device recognizers turns speech into text. All of them run on this Mac.
package enum LocalSpeechEngine: String, CaseIterable, Sendable {
    /// `SFSpeechRecognizer`, on every supported macOS. Takes hints.
    case classic
    /// `DictationTranscriber`, macOS 26 and later. Takes hints.
    case dictation
    /// `SpeechTranscriber`, macOS 26 and later. It ignores hints.
    case transcriber

    static let defaultsKey = "speechEngine"
    static let standard = LocalSpeechEngine.classic

    /// `defaults write <bundle id> speechEngine dictation` tries another one from the next connection on.
    package static var chosen: LocalSpeechEngine {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init) ?? standard
    }
}

/// One utterance on its way through a recognizer. Results come with the whole hypothesis so far.
protocol SpeechRecognition: Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
    func endAudio()
    func cancel()
}

/// `failure` is the code of the recognizer. Nil with `final` means that it heard everything.
typealias SpeechResult = @Sendable (_ text: String, _ final: Bool, _ failure: Int?) async -> Void

/// The recognizer of macOS 14 and 15, and the fallback on later ones.
final class ClassicRecognition: SpeechRecognition, @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let task: SFSpeechRecognitionTask

    init(_ recognizer: SFSpeechRecognizer, hints: [String], result: @escaping SpeechResult) {
        request = LocalSpeech.request(hints: hints)
        task = recognizer.recognitionTask(with: request) { found, error in
            let text = found?.bestTranscription.formattedString ?? ""
            let final = found?.isFinal == true
            let failure = (error as NSError?)?.code
            Task { await result(text, final, failure) }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
    func endAudio() { request.endAudio() }
    func cancel() { task.cancel() }
}

/// What the newer recognizers need for one language. Made only when the language is already on this Mac.
@available(macOS 26.0, *)
struct ModernSpeech: Sendable {
    let engine: LocalSpeechEngine
    let locale: Locale
    let format: AVAudioFormat

    /// Nil when the engine cannot run now. Never downloads a model: the caller goes on with the classic recognizer.
    static func prepare(_ engine: LocalSpeechEngine, locales: [Locale]) async -> ModernSpeech? {
        for wanted in locales {
            let locale: Locale?
            switch engine {
            case .classic: return nil
            case .dictation: locale = await DictationTranscriber.supportedLocale(equivalentTo: wanted)
            case .transcriber: locale = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocale(equivalentTo: wanted) : nil
            }
            guard let locale else { continue }
            // A model that is on the Mac still counts as missing until this app has reserved its language.
            _ = try? await AssetInventory.reserve(locale: locale)
            let module = Module(engine, locale).any
            guard await AssetInventory.status(forModules: [module]) == .installed,
                  let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { continue }
            return ModernSpeech(engine: engine, locale: locale, format: format)
        }
        return nil
    }

    enum Module {
        case dictation(DictationTranscriber), transcriber(SpeechTranscriber)

        init(_ engine: LocalSpeechEngine, _ locale: Locale) {
            self = engine == .transcriber
                ? .transcriber(SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                                 reportingOptions: [.volatileResults, .fastResults], attributeOptions: []))
                : .dictation(DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
                                                  reportingOptions: [.volatileResults], attributeOptions: []))
        }

        var any: any SpeechModule {
            switch self {
            case .dictation(let module): return module
            case .transcriber(let module): return module
            }
        }
    }
}

/// Finished segments stay; the one still being heard is replaced each time.
struct SpeechSegments {
    private var finished = ""
    private(set) var text = ""

    mutating func add(_ segment: String, final: Bool) {
        let joined = Self.join(finished, segment)
        if final { finished = joined }
        text = joined
    }

    private static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        // Languages without spaces between words bring none, and none is added.
        let needsSpace = !last.isWhitespace && !first.isWhitespace && last.isASCII && first.isASCII && !first.isPunctuation
        return a + (needsSpace ? " " : "") + b
    }
}

/// One utterance, one analyzer, so that nothing said before or after can get into it.
@available(macOS 26.0, *)
final class ModernRecognition: SpeechRecognition, @unchecked Sendable {
    private let input = AsyncStream<AnalyzerInput>.makeStream()
    private let converter: Converter
    private let format: AVAudioFormat
    private let work: Task<Void, Never>

    init(_ speech: ModernSpeech, hints: [String], result: @escaping SpeechResult) {
        format = speech.format
        converter = Converter(to: speech.format)
        let audio = input.stream
        work = Task(priority: .userInitiated) {
            let module = ModernSpeech.Module(speech.engine, speech.locale)
            let analyzer = SpeechAnalyzer(modules: [module.any], options: .init(priority: .userInitiated, modelRetention: .lingering))
            await withTaskCancellationHandler {
                do {
                    if !hints.isEmpty {
                        let context = AnalysisContext()
                        context.contextualStrings[.general] = hints
                        try await analyzer.setContext(context)
                    }
                    try await analyzer.start(inputSequence: Self.ending(audio, analyzer))
                    var heard = SpeechSegments()
                    func add(_ text: AttributedString, _ final: Bool) async {
                        heard.add(String(text.characters), final: final)
                        // Final here is one segment. The utterance ends with the audio.
                        await result(heard.text, false, nil)
                    }
                    switch module {
                    case .dictation(let module): for try await found in module.results { await add(found.text, found.isFinal) }
                    case .transcriber(let module): for try await found in module.results { await add(found.text, found.isFinal) }
                    }
                    await result(heard.text, true, nil)
                } catch {
                    await analyzer.cancelAndFinishNow()
                    await result("", false, (error as NSError).code)
                }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        }
    }

    /// The analyzer does not finish by itself when its input ends.
    private static func ending(_ audio: AsyncStream<AnalyzerInput>, _ analyzer: SpeechAnalyzer) -> AsyncStream<AnalyzerInput> {
        let (stream, writer) = AsyncStream<AnalyzerInput>.makeStream()
        Task(priority: .userInitiated) {
            for await piece in audio { writer.yield(piece) }
            writer.finish()
            do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch { await analyzer.cancelAndFinishNow() }
        }
        return stream
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let data = converter.convert(buffer),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
              let samples = out.int16ChannelData?[0] else { return }
        out.frameLength = out.frameCapacity
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: data.count))
        input.continuation.yield(AnalyzerInput(buffer: out))
    }

    func endAudio() { input.continuation.finish() }

    func cancel() {
        input.continuation.finish()
        work.cancel()
    }
}
