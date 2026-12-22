import AVFoundation
import Speech

/// Adapts local recognition to the existing ordered utterance and cancellation machinery.
/// The stream stays in process. No network transcription fallback is allowed.
final class LocalSpeech: TranscriptionSocket, @unchecked Sendable {
    private let events = AsyncStream<String>.makeStream()
    private let engine: Engine

    init() throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
            let recognizer = [Locale.current, Locale(identifier: "en-US")].compactMap({ SFSpeechRecognizer(locale: $0) }
            )
            .first(where: { $0.supportsOnDeviceRecognition })
        else {
            throw ProviderError.invalidConfig(
                "Enable Speech Recognition and install an on-device dictation language in System Settings.")
        }
        engine = Engine(recognizer, events.continuation)
    }

    func send(_ text: String) async throws { try await engine.process(text) }
    func append(_ pcm: Data, id: String?) async throws { try await engine.append(pcm, id: id) }
    func receive() async throws -> String {
        for await event in events.stream { return event }
        throw ProviderError.streamEnded
    }
    func ping(_ pong: @escaping @Sendable (Error?) -> Void) { pong(nil) }
    func close() {
        events.continuation.finish()
        Task { [engine] in await engine.stop() }
    }

    static func request(hints: [String]) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = hints
        return request
    }

    /// Count quiet samples even while the first on-device hypothesis is in
    /// flight. Only recognized speech can end a turn. Forget a burst that was
    /// followed by a whole pause with no words, so idle time cannot end the next one.
    struct HandsFreePause {
        private static let required = Int(Microphone.sampleRate * 0.6)
        private var quiet: Int?

        mutating func shouldCommit(_ samples: UnsafeBufferPointer<Int16>, started: Bool) -> Bool {
            if let last = samples.lastIndex(where: { abs(Int($0)) > 550 }) {
                quiet = samples.count - last - 1
            } else if started || quiet != nil {
                quiet = (quiet ?? 0) + samples.count
            }
            guard let quiet, quiet >= Self.required else { return false }
            self.quiet = nil
            return started
        }
    }

    private actor Engine {
        let recognizer: SFSpeechRecognizer
        let output: AsyncStream<String>.Continuation
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false)!
        var handsFree = false, closed = false
        var hints: [String] = []
        var active: String?
        var tasks: [String: SFSpeechRecognitionTask] = [:]
        var request: SFSpeechAudioBufferRecognitionRequest?
        var started = false
        var pause = HandsFreePause()
        var earlyFinal = false
        var lastPartial = ""

        init(_ recognizer: SFSpeechRecognizer, _ output: AsyncStream<String>.Continuation) {
            self.recognizer = recognizer
            self.output = output
        }

        func emit(_ type: String, _ id: String = "", text: String = "") {
            output.yield(TranscriptionProtocol.json(["type": type, "item_id": id, "transcript": text]))
        }

        func process(_ command: String) throws {
            guard !closed, let event = try JSONSerialization.jsonObject(with: Data(command.utf8)) as? [String: Any]
            else { throw ProviderError.streamEnded }
            switch event["type"] as? String {
            case "session.update":
                let session = event["session"] as? [String: Any]
                let audio = session?["audio"] as? [String: Any]
                let input = audio?["input"] as? [String: Any]
                handsFree = input?["turn_detection"] is [String: Any]
                hints = (input?["transcription"] as? [String: Any])?["keywords"] as? [String] ?? []
                emit("session.updated")
            case "input_audio_buffer.commit": commit()
            case "input_audio_buffer.clear":
                if let id = active { tasks.removeValue(forKey: id)?.cancel() }
                reset()
            default: break
            }
        }

        func append(_ data: Data, id: String?) throws {
            guard !closed, data.count > 0, data.count.isMultiple(of: 2),
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(data.count / 2)),
                let samples = buffer.int16ChannelData?[0]
            else { throw ProviderError.streamEnded }
            buffer.frameLength = buffer.frameCapacity
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: data.count))
            if active == nil { begin(id ?? UUID().uuidString) }
            request?.append(buffer)
            if handsFree, pause.shouldCommit(UnsafeBufferPointer(start: samples, count: data.count / 2), started: started) {
                commit()
            }
        }

        func begin(_ id: String) {
            active = id
            let input = LocalSpeech.request(hints: hints)
            request = input
            tasks[id] = recognizer.recognitionTask(with: input) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString ?? ""
                let final = result?.isFinal == true
                let failure = (error as NSError?)?.code
                Task { await self?.result(id, text, final, failure) }
            }
        }

        func result(_ id: String, _ text: String, _ final: Bool, _ failure: Int?) {
            guard !closed, tasks[id] != nil else { return }
            if active == id && handsFree && !text.isEmpty && !started {
                started = true
                emit("input_audio_buffer.speech_started", id)
            }
            // Apple revises the entire hypothesis, including words already seen.
            guard final || failure != nil else {
                if active == id, !earlyFinal, text != lastPartial {
                    lastPartial = text
                    emit(TranscriptionProtocol.eventPrefix + "snapshot", id, text: text)
                }
                return
            }
            if active == id {
                if handsFree && !started {
                    tasks[id] = nil
                    reset()
                    if failure != nil && failure != 1110 { output.finish() }
                    return
                }
                if !handsFree {
                    // Never execute an early fragment if the recognizer ended before key release.
                    earlyFinal = true
                    return
                }
                commit()
            }
            finish(id, text, failed: failure != nil && failure != 1110)
        }

        func commit() {
            guard let id = active else { return }
            if handsFree { emit("input_audio_buffer.speech_stopped", id) }
            emit("input_audio_buffer.committed", id)
            request?.endAudio()
            if earlyFinal { finish(id, "", failed: true) }
            reset()
        }

        func finish(_ id: String, _ text: String, failed: Bool) {
            tasks[id] = nil
            emit(TranscriptionProtocol.eventPrefix + (failed ? "failed" : "completed"), id, text: text)
        }

        func reset() {
            request = nil
            active = nil
            started = false
            pause = HandsFreePause()
            earlyFinal = false
            lastPartial = ""
        }

        func stop() {
            closed = true
            for task in tasks.values { task.cancel() }
            tasks.removeAll()
            reset()
        }
    }
}
