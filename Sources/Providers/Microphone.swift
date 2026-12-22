import AVFoundation
import Foundation

/// Source of 24 kHz mono 16-bit little-endian PCM, delivered in order.
public protocol AudioSource: AnyObject, Sendable {
    func start() throws -> AsyncStream<Data>
    func stop()
}

/// Microphone through AVAudioEngine. Audio is converted in the tap and handed over in bounded
/// chunks; nothing is written to disk. The caller is responsible for microphone permission.
///
/// When the input device or its format changes, such as AirPods connecting, AVAudioEngine stops. The microphone then
/// starts a new engine for the new input and goes on yielding into the same stream, so callers notice nothing. If no
/// new engine starts, the stream finishes.
///
/// Engines are opened and closed outside the lock, so `stop()` never waits for one that is starting. The last call of
/// `start()` or `stop()` wins: an engine opened for a session that is over is closed again.
public final class Microphone: AudioSource, @unchecked Sendable {
    public static let sampleRate = 24_000.0
    /// A device switch, such as to Bluetooth, can take seconds to settle: a first wait, then tries half a second apart.
    static let settleDelay = 0.3
    static let restartTries = 10
    static let restartDelay = 0.5

    private let lock = NSLock()
    private let restarts = DispatchQueue(label: "io.github.withalignai.skysteer.microphone")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var continuation: AsyncStream<Data>.Continuation?
    /// Changes with every start and stop, so an engine opened meanwhile knows it is no longer wanted.
    private var session = 0

    public init() {}

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        Self.close(engine)
    }

    public func start() throws -> AsyncStream<Data> {
        let session = end()
        // Bounded: if the consumer falls behind, the oldest audio is dropped rather than piling up.
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(200))
        let engine = AVAudioEngine()
        // Before the engine starts, so a change while it starts is not missed.
        let observer = watch(engine, session: session)
        do {
            try Self.open(engine, into: continuation)
        } catch {
            NotificationCenter.default.removeObserver(observer)
            continuation.finish()
            throw error
        }
        lock.lock()
        guard session == self.session else {
            // A later start or a stop came meanwhile.
            lock.unlock()
            NotificationCenter.default.removeObserver(observer)
            Self.close(engine)
            continuation.finish()
            return stream
        }
        (self.engine, self.observer, self.continuation) = (engine, observer, continuation)
        lock.unlock()
        // A change that came before the engine was installed found nothing to restart.
        if !engine.isRunning { scheduleRestart(session, from: engine, attempt: 1, after: Self.settleDelay) }
        return stream
    }

    public func stop() {
        _ = end()
    }

    /// Ends the current session and returns the number of the next one. The stream finishes before its engine closes.
    private func end() -> Int {
        lock.lock()
        session += 1
        let session = self.session
        let (engine, observer, continuation) = (self.engine, self.observer, self.continuation)
        (self.engine, self.observer, self.continuation) = (nil, nil, nil)
        lock.unlock()
        continuation?.finish()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        Self.close(engine)
        return session
    }

    private func watch(_ engine: AVAudioEngine, session: Int) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                               queue: nil) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            // Never on the posting thread: the engine must outlive its notification handler.
            scheduleRestart(session, from: engine, attempt: 1, after: Self.settleDelay)
        }
    }

    private func scheduleRestart(_ session: Int, from old: AVAudioEngine?, attempt: Int, after delay: Double) {
        restarts.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.restart(session, from: old, attempt: attempt)
        }
    }

    /// Runs on `restarts`, one at a time. Takes the old engine under the lock and opens the new one outside it.
    private func restart(_ session: Int, from old: AVAudioEngine?, attempt: Int) {
        lock.lock()
        // A notification the engine posted twice, or a session that is over, needs no new engine.
        guard session == self.session, engine === old, let continuation else { return lock.unlock() }
        let observer = self.observer
        (self.engine, self.observer) = (nil, nil)
        lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        Self.close(old)

        let engine = AVAudioEngine()
        let next = watch(engine, session: session)
        var running = false
        do {
            try Self.open(engine, into: continuation)
            // A change may have come while it started.
            running = engine.isRunning
        } catch {}

        lock.lock()
        let wanted = session == self.session && self.engine == nil
        if wanted, running { (self.engine, self.observer) = (engine, next) }
        let giveUp = wanted && !running && attempt >= Self.restartTries
        if giveUp { self.continuation = nil }
        lock.unlock()
        if wanted, running { return }

        NotificationCenter.default.removeObserver(next)
        Self.close(engine)
        if giveUp {
            continuation.finish()
        } else if wanted {
            scheduleRestart(session, from: nil, attempt: attempt + 1, after: Self.restartDelay)
        }
    }

    /// Installs the tap and starts the engine. Leaves nothing installed when it throws.
    private static func open(_ engine: AVAudioEngine, into continuation: AsyncStream<Data>.Continuation) throws {
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              AVAudioConverter(from: from, to: to) != nil else {
            throw ProviderError.invalidConfig("The microphone format is not supported.")
        }
        let converter = Converter(to: to)
        // No format: a tap format that no longer matches the hardware raises an exception Swift cannot catch, and a
        // device switch is exactly when that happens. The converter follows the format of each buffer instead.
        input.installTap(onBus: 0, bufferSize: 2400, format: nil) { buffer, _ in
            if let data = converter.convert(buffer) { continuation.yield(data) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw ProviderError.invalidConfig("The microphone could not start.")
        }
    }

    private static func close(_ engine: AVAudioEngine?) {
        guard let engine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }
}

/// Converts tap buffers to 24 kHz mono PCM16, remade whenever the buffers come in another format. Used only by one
/// tap, which hands over one buffer at a time.
final class Converter: @unchecked Sendable {
    private let to: AVAudioFormat
    private var converter: AVAudioConverter?

    init(to: AVAudioFormat) { self.to = to }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        // Discrete microphone arrays have no speaker positions. The default
        // AVAudioConverter mix can return all zeros for every input channel.
        // Select the strongest channel without cancelling out-of-phase mics.
        if buffer.format.channelCount > 1, !buffer.format.isInterleaved,
           let channels = buffer.floatChannelData, buffer.frameLength > 0 {
            let count = Int(buffer.frameLength)
            var best = 0, strongest: Float = -1
            for channel in 0..<Int(buffer.format.channelCount) {
                let samples = UnsafeBufferPointer(start: channels[channel], count: count)
                let energy = samples.reduce(Float.zero) { $0 + $1 * $1 }
                if energy > strongest { best = channel; strongest = energy }
            }
            guard let mono = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
                  let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
                  let samples = input.floatChannelData?[0] else { return nil }
            input.frameLength = buffer.frameLength
            samples.update(from: channels[best], count: count)
            return resample(input)
        }
        return resample(buffer)
    }

    private func resample(_ buffer: AVAudioPCMBuffer) -> Data? {
        let from = buffer.format
        guard from.sampleRate > 0, from.channelCount > 0 else { return nil }
        if converter?.inputFormat != from { converter = AVAudioConverter(from: from, to: to) }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * to.sampleRate / from.sampleRate) + 64
        guard let pcm = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: capacity) else { return nil }
        var used = false
        converter.convert(to: pcm, error: nil) { _, status in
            if used {
                status.pointee = .noDataNow
                return nil
            }
            used = true
            status.pointee = .haveData
            return buffer
        }
        guard pcm.frameLength > 0, let samples = pcm.int16ChannelData?[0] else { return nil }
        return Data(bytes: samples, count: Int(pcm.frameLength) * 2)
    }
}
