import Foundation
import SkySteerCore

public enum VoiceStatus: String, Sendable {
    case listening, speaking, transcribing, off, failed
    /// What was said had no words in it. Another status follows at once.
    case unheard
}

/// Finer-grained voice events for UI and tests. Text stays in memory; never log it.
public enum VoiceEvent: Sendable, Equatable {
    case connected
    case speechStarted
    /// The user started speaking again while an earlier sentence was pending or had just started a run.
    case bargeIn
    case partial(String)
    case final(String, accepted: Bool)
    case empty
    /// A fragment or final arrived for an already-settled or unknown sentence; it was ignored.
    case droppedLate
    case failed(ProviderError)
    case closed
}

/// What voice input drives. The app connects it to the live brain; tests use a recorder.
public protocol SpeechTarget: AnyObject, Sendable {
    var speechTicket: Int { get }
    /// Speech started. Voids whatever is running and returns the ticket its words belong to. Nil when nothing said counts.
    func holdForSpeech() -> Int?
    /// A replaceable on-device hypothesis. Never treated as a final instruction.
    func preview(_ text: String, ticket: Int?)
    /// The whole sentence.
    @discardableResult func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool
    /// Words that began with `ticket` were lost. Whatever runs must not go on by itself, unless something newer has
    /// already replaced them.
    func stop(_ reason: String, ticket: Int?)
    /// What started at `ticket` held no words at all, not even partly: music, a cough, typing. What it held goes on.
    func heardNothing(ticket: Int?)
    /// What `heardNothing` let go of goes on, and words have come after all. Holds like `holdForSpeech` and returns the new
    /// ticket. Nil when a stop, typed words or the end of the session have replaced what began with `ticket`.
    func holdAgain(ticket: Int?) -> Int?
}

public extension SpeechTarget {
    func preview(_ text: String, ticket: Int?) {}
}

public struct VoiceOptions: Sendable {
    /// Push to talk: the client says where a sentence ends, and this model takes no turn detection.
    public var model = "gpt-live-transcribe"
    /// Hands-free: the service says where a sentence starts and ends, which this model supports.
    public var handsFreeModel = "gpt-transcribe"
    public var endpoint = OpenAITranscriptionSocket.endpoint
    /// Optional transcription prompt; omitted by default so language detection stays unbiased.
    public var prompt: String? = nil
    /// Languages to expect, as ISO 639-1 codes. Empty leaves them out.
    public var languages: [String] = []
    /// Names that may be said. Asked for, off the main thread, when hands-free opens and before the sound of a hold is
    /// uploaded. Never log them.
    public var keywords: @Sendable () -> [String] = { [] }
    /// More names that may be said, such as those on screen. Only for recognition on this Mac: they are never part of a
    /// session update. Asked for with each utterance, off the main thread. Never log them.
    public var localHints: @Sendable () -> [String] = { [] }
    /// Push to talk: shortest audio worth committing on release (seconds).
    public var minCommit: TimeInterval = 0.1
    public var readyTimeout: TimeInterval = 5
    /// Without a transcript for this long after the end of a sentence, none is expected.
    public var finalTimeout: TimeInterval = 5
    /// Hands-free: a sentence the service keeps open this long, such as music, lets what it held go on. Its words, if it
    /// has any, hold again when they come.
    public var releaseAfter: TimeInterval = 8
    /// Audio buffered before the service is ready, at most.
    public var maxBacklog: TimeInterval = 30
    public var tick: TimeInterval = 0.05
    // Synthetic and externally paced sources may legitimately start with no buffers.
    var microphoneStartupTimeout: TimeInterval?
    /// Push to talk: nothing is uploaded or shown before the key has been down this long.
    public var holdAfter = TalkKey.holdAfter
    /// Push to talk: the microphone hands over sound in pieces, and the one under way at release still has the end of
    /// the last word. So it stays open this long after the release.
    public var releaseTail: TimeInterval = 0.15
    /// Push to talk: a connection can be gone without a sign, so between two sentences it is asked this often whether it
    /// is still there, and has `pongWithin` to answer. A press trusts none that has been silent for longer than both.
    public var pingEvery: TimeInterval = 15, pongWithin: TimeInterval = 5
    /// The service ends a session after an hour, unless it says when. Between two sentences it is replaced this long before:
    /// for push to talk with the next press, hands-free at once.
    public var sessionLength: TimeInterval = 3600, expiryMargin: TimeInterval = 300
    /// A connection kept ready that ends is replaced at once if it has lasted for `reconnectMost`. Otherwise after
    /// `reconnectAfter`, and after twice as long each time, up to `reconnectMost`.
    public var reconnectAfter: TimeInterval = 15, reconnectMost: TimeInterval = 300

    public init() {}

    static let bytesPerSecond = 48_000.0
}

/// Real-time voice input: streaming transcription over WebSocket, and ordered finals tied to the target's tickets. With
/// the talk key the user says where a sentence ends; hands-free the transcription service does.
public final class VoiceInput: Sendable {
    private let controller: VoiceController

    /// The microphone and on-device transcription, driving any target.
    public convenience init(target: any SpeechTarget, apiKey: String, options: VoiceOptions = .init(),
                            onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                            onLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        var options = options
        options.microphoneStartupTimeout = 2
        self.init(target: target, options: options, audio: Microphone(),
                  connect: { [localHints = options.localHints] in try LocalSpeech(localHints: localHints) },
                  onStatus: onStatus, onLevel: onLevel)
    }

    public init(target: any SpeechTarget, options: VoiceOptions = .init(), audio: any AudioSource,
                connect: @escaping @Sendable () throws -> any TranscriptionSocket,
                clock: @escaping @Sendable () -> TimeInterval = { labNow() },
                asleep: @escaping @Sendable () -> TimeInterval = { timeAsleep() },
                onStatus: @escaping @Sendable (VoiceStatus) -> Void,
                onEvent: @escaping @Sendable (VoiceEvent) -> Void = { _ in },
                onLevel: @escaping @Sendable (Double) -> Void = { _ in }) {
        controller = VoiceController(target: target, options: options, audio: audio, connect: connect,
                                     clock: clock, asleep: asleep, onStatus: onStatus, onEvent: onEvent, onLevel: onLevel)
    }

    /// Keeps a connection ready for push to talk until `retire` or `abort`, so a press need not wait for one. Opens no
    /// microphone and sends neither sound nor hints. `allowed` is asked each time before one is opened.
    public func keepReady(if allowed: @escaping @Sendable () -> Bool) async { await controller.keepReady(if: allowed) }

    /// Opens the microphone and a transcription connection. `continuous: false` is push to talk: actions are held from
    /// this moment until what was said is transcribed. Its connection stays open for the next press, its microphone not.
    public func start(continuous: Bool) async throws { try await controller.start(continuous: continuous) }

    /// Push-to-talk release: closes the microphone and commits what was said. Hands-free closes the microphone at once,
    /// ends a sentence still being said there, delivers what was said, then closes.
    public func finishSpeaking() async { await controller.finish() }

    /// The key was only tapped or belonged to a shortcut. Nothing of this press is submitted.
    public func cancelSpeaking() async { await controller.cancelSpeaking() }

    /// Push to talk gives the microphone up, and it is closed when this returns. What was let go of is still delivered;
    /// the connection closes after that, or now, and none is kept ready.
    public func retire() async { await controller.retire() }

    /// Closes at once. Anything that arrives afterwards is discarded.
    public func abort() async { await controller.abort() }

    /// Returns once every connection of this input is over: its last sentences delivered or given up, and closed.
    /// Hands-free after `finishSpeaking` takes at most `finalTimeout` after the service is ready.
    public func untilOver() async { await controller.untilOver() }

    var currentEngine: VoiceEngine? { get async { await controller.engine } }
    /// Before the last connection opened ahead of a press, or the next one.
    var reconnectPause: TimeInterval { get async { await controller.pause } }
}

/// How long the Mac has slept since it started. `labNow` leaves that time out.
public func timeAsleep() -> TimeInterval {
    let awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - awake) / 1_000_000_000
}

actor VoiceController {
    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    private let clock: @Sendable () -> TimeInterval
    private let asleep: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void
    private let onLevel: @Sendable (Double) -> Void
    private(set) var engine: VoiceEngine?
    private var openedAt: TimeInterval = 0
    /// Replaced or retired, but perhaps still waiting for the transcript of their last sentence.
    private var ending: [VoiceEngine] = []
    private var isAborted = false
    /// Set while a connection is kept ready: whether one may be opened ahead of a press.
    private var mayConnect: (@Sendable () -> Bool)?
    private var reopening: Task<Void, Never>?
    private(set) var pause: TimeInterval = 0

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, clock: @escaping @Sendable () -> TimeInterval,
         asleep: @escaping @Sendable () -> TimeInterval,
         onStatus: @escaping @Sendable (VoiceStatus) -> Void, onEvent: @escaping @Sendable (VoiceEvent) -> Void,
         onLevel: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.clock = clock
        self.asleep = asleep
        self.onStatus = onStatus
        self.onEvent = onEvent
        self.onLevel = onLevel
    }

    func keepReady(if allowed: @escaping @Sendable () -> Bool) async {
        guard !isAborted else { return }
        mayConnect = allowed
        await openAhead()
    }

    private func openAhead() async {
        guard engine == nil, let mayConnect, mayConnect() else { return }
        // If it cannot open, `ended` hears of it.
        try? await makeEngine(continuous: false).start(talking: false)
    }

    /// The current one from here on, so a press, an abort and the next connection opened ahead all see it at once.
    private func makeEngine(continuous: Bool) -> VoiceEngine {
        let next = VoiceEngine(target: target, options: options, audio: audio, connect: connect, continuous: continuous,
                               clock: clock, asleep: asleep, onStatus: onStatus, onEvent: onEvent, onLevel: onLevel,
                               onOver: { [weak self] engine, error in Task { await self?.ended(engine, error) } })
        (engine, openedAt) = (next, clock() + asleep())
        return next
    }

    private func ended(_ old: VoiceEngine, _ error: ProviderError?) {
        ending.removeAll { $0 === old }
        guard engine === old else { return }
        engine = nil
        reopening?.cancel()
        // The next press tries again and tells the user.
        guard mayConnect != nil, error?.staysUntilFixed != true else { return }
        let lasted = clock() + asleep() - openedAt >= options.reconnectMost
        pause = lasted ? 0 : min(max(pause * 2, options.reconnectAfter), options.reconnectMost)
        reopening = Task { [weak self, pause] in
            guard (try? await Task.sleep(for: .seconds(pause), clock: .continuous)) != nil else { return }
            await self?.openAhead()
        }
    }

    func start(continuous: Bool) async throws {
        if !continuous, engine != nil {
            await endingGivesWay()
            // An abort or another connection may have come meanwhile.
            guard !isAborted else { throw CancellationError() }
            if let engine, try await engine.beginTalking() { return }
        }
        guard !isAborted else { throw CancellationError() }
        if let engine { ending.append(engine) }
        let next = makeEngine(continuous: continuous)
        await endingGivesWay()
        try await next.start()
    }

    /// A connection that is only waiting for its last finals may finish on its own, without a word about the microphone;
    /// one that is still listening is closed so two microphones never run at once.
    private func endingGivesWay() async {
        for other in ending where await !other.giveWay() { ending.removeAll { $0 === other } }
    }

    func finish() async { await engine?.finish() }
    func untilOver() async { for other in ending + [engine].compactMap({ $0 }) { await other.untilOver() } }
    func cancelSpeaking() async { await engine?.cancelTalking() }

    func retire() async {
        stopKeeping()
        guard let engine else { return }
        while await engine.isCatchingTheLastWord { try? await Task.sleep(nanoseconds: 10_000_000) }
        if self.engine === engine {
            ending.append(engine)
            self.engine = nil
        }
        await engine.retire()
    }

    func abort() async {
        isAborted = true
        stopKeeping()
        let all = ending + [engine].compactMap { $0 }
        (ending, engine) = ([], nil)
        for other in all { await other.abort() }
    }

    private func stopKeeping() {
        mayConnect = nil
        reopening?.cancel()
    }
}

private extension ProviderError {
    /// Connecting again ahead of a press does not help: the user has to change something, or the service refused the
    /// handshake, which says no more than its status. The next press still tries and tells the user.
    var staysUntilFixed: Bool {
        switch self {
        case .missingKey, .invalidConfig, .unauthorized, .forbidden, .modelNotFound, .quotaExceeded, .rateLimited, .badRequest:
            return true
        default: return false
        }
    }
}

/// One connection, with one microphone session or, for push to talk, one for each press. A new connection is a new
/// engine, so results from an old one have nowhere to go.
actor VoiceEngine {
    enum Outcome: Equatable { case text(String), empty, failed }

    struct Utterance {
        var itemID: String?
        var ticket: Int?
        var committed = false
        var committedAt: TimeInterval = 0
        var partial = ""
        var result: Outcome?
        var audioBytes = 0
        /// The service has said that `itemID` is this sentence.
        var confirmed = false
        /// Never committed: a tap, a shortcut or too short a sound.
        var dropped = false
        var startedAt: TimeInterval
        /// It went on for long without words, so what it held goes on. Words that come after all hold it again.
        var isReleased = false

        var hasWords: Bool { !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private let target: any SpeechTarget
    private let options: VoiceOptions
    private let audio: any AudioSource
    private let connect: @Sendable () throws -> any TranscriptionSocket
    let continuous: Bool
    private let clock: @Sendable () -> TimeInterval
    private let asleep: @Sendable () -> TimeInterval
    private let onStatus: @Sendable (VoiceStatus) -> Void
    private let onEvent: @Sendable (VoiceEvent) -> Void
    private let onLevel: @Sendable (Double) -> Void
    /// Once, with what ended the connection if it was not asked to.
    private let onOver: @Sendable (VoiceEngine, ProviderError?) -> Void

    private var socket: (any TranscriptionSocket)?
    private enum Packet: Sendable {
        case control(String)
        case audio(Data, String?)
    }
    private var outbox: AsyncStream<Packet>.Continuation?
    private(set) var tasks: [Task<Void, Never>] = []
    private var timer: Task<Void, Never>?
    private(set) var utterances: [Utterance] = []
    private var settledItems: Set<String> = []
    /// Counts the connections this engine has used. Events of an earlier one are late.
    private var connection = 0
    /// Hands-free: the last moment of sound, for a connection that takes over between two sentences.
    private var recent: [Data] = [], recentBytes = 0
    /// Hands-free: when it last connected again by itself after a connection was lost, counting the time asleep.
    private var reconnectedAt: TimeInterval?
    /// What waits for the service to be ready, in order.
    private var backlog: [Packet] = []
    private var backlogBytes = 0
    private(set) var ready = false
    private(set) var isEnding = false
    private(set) var isOver = false
    /// A newer connection has the microphone.
    private var isReplaced = false
    private var simplified = false
    /// The last session update handed over, and how many of hints the service has not answered yet.
    private var session = "", unansweredHints = 0
    /// Every update with hints handed over, so a refusal before the service is ready can take back those still waiting.
    private var hintsPosted: Set<String> = []
    /// When the service was last heard, and when it was asked for a sign of life it has not given yet.
    private var heardAt: TimeInterval = 0, pingedAt: TimeInterval?
    private var expiresAt: TimeInterval = 0, asleepAtStart: TimeInterval = 0
    /// What ended the connection during a press that may still be only a tap.
    private var lost: ProviderError?
    private var startedAt: TimeInterval = 0
    private var lastAccepted = false
    /// Counts the times the microphone was opened. Sound of an earlier time is late.
    private var microphone = 0, isMicrophoneOpen = false
    private var listener: Task<Void, Never>?
    /// Push to talk: when the key went down, and the sound since then while it may still be only a tap.
    private var pressedAt: TimeInterval = 0, withheld: [Data]?
    /// Push to talk: when the microphone of this press was open. A tap or shortcut seen meanwhile is cancelled only after.
    private var microphoneOpenedAt: TimeInterval = 0
    /// Push to talk: when the key was let go, until the last piece of sound is in.
    private var releasedAt: TimeInterval?
    private(set) var status: VoiceStatus = .off
    /// Those waiting for the end of the connection.
    private var overWaiters: [CheckedContinuation<Void, Never>] = []

    init(target: any SpeechTarget, options: VoiceOptions, audio: any AudioSource,
         connect: @escaping @Sendable () throws -> any TranscriptionSocket, continuous: Bool,
         clock: @escaping @Sendable () -> TimeInterval, asleep: @escaping @Sendable () -> TimeInterval,
         onStatus: @escaping @Sendable (VoiceStatus) -> Void, onEvent: @escaping @Sendable (VoiceEvent) -> Void,
         onLevel: @escaping @Sendable (Double) -> Void,
         onOver: @escaping @Sendable (VoiceEngine, ProviderError?) -> Void) {
        self.target = target
        self.options = options
        self.audio = audio
        self.connect = connect
        self.continuous = continuous
        self.clock = clock
        self.asleep = asleep
        self.onStatus = onStatus
        self.onEvent = onEvent
        self.onLevel = onLevel
        self.onOver = onOver
    }

    // MARK: Lifecycle

    /// `talking: false` only connects, for a press that may come later.
    func start(talking: Bool = true) throws {
        guard socket == nil, !isOver else { return }
        let socket: any TranscriptionSocket
        do { socket = try connect() } catch {
            shutdown(ProviderError.from(error))
            throw error
        }
        use(socket)
        do { if continuous { try openMicrophone() } else if talking { try beginTalking() } } catch {
            shutdown()
            throw error
        }
        startTimer()
        // Nothing about this Mac goes out before the user has spoken.
        session = sessionUpdate(hints: continuous)
        enqueue(session)
        if continuous { setStatus(.listening) }
    }

    /// Reads and writes `socket` from here on. Whatever is still under way on an earlier one is late.
    private func use(_ socket: any TranscriptionSocket) {
        connection += 1
        let id = connection
        self.socket = socket
        (startedAt, asleepAtStart) = (clock(), asleep())
        (heardAt, pingedAt, expiresAt) = (startedAt, nil, startedAt + options.sessionLength)
        let (out, continuation) = AsyncStream<Packet>.makeStream()
        outbox = continuation
        // One writer keeps every client event in order without suspending the actor.
        tasks.append(Task { [weak self] in
            for await packet in out {
                do {
                    switch packet {
                    case .control(let text): try await socket.send(text)
                    case .audio(let pcm, let item):
                        if let local = socket as? LocalSpeech { try await local.append(pcm, id: item) }
                        else { try await socket.send(TranscriptionProtocol.append(pcm)) }
                    }
                } catch {
                    await self?.connectionLost(error, on: id)
                    return
                }
            }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receive()
                    await self?.handle(text, on: id)
                } catch {
                    await self?.connectionLost(error, on: id)
                    return
                }
            }
        })
    }

    private func sessionUpdate(hints: Bool) -> String {
        TranscriptionProtocol.sessionUpdate(model: continuous ? options.handsFreeModel : options.model, serverTurns: continuous,
                                            prompt: hints ? options.prompt : nil, languages: hints ? options.languages : [],
                                            keywords: hints ? options.keywords() : [], simplified: simplified)
    }

    /// For the first hold, and later when apps were opened or closed. Only before any sound of a sentence, and while none is
    /// being transcribed: an update in the middle of one can cost the sound before it. What was refused is not sent again.
    private func sendHints() {
        guard !simplified, utterances.count == 1 else { return }
        let next = sessionUpdate(hints: true)
        guard next != session else { return }
        session = next
        unansweredHints += 1
        hintsPosted.insert(next)
        post(next)
    }

    /// Nothing is said or transcribed.
    private var isIdle: Bool { !continuous && !isEnding && utterances.isEmpty }

    /// Runs often only while something is said or transcribed. Counts the time the Mac is asleep.
    private func startTimer() {
        timer?.cancel()
        timer = Task { [weak self] in
            while let pace = await self?.pace {
                guard (try? await Task.sleep(for: .seconds(pace), clock: .continuous)) != nil else { return }
                await self?.tick()
            }
        }
    }

    private var pace: TimeInterval { !isIdle ? max(options.tick, 0.005) : ready ? options.pingEvery : options.readyTimeout }

    private var waitingForBufferSince: TimeInterval?
    private var retriedCapture = false

    // An engine can report running without delivering usable samples. Retry only
    // before the first signal, never splice a new recording into an utterance.
    private func checkCapture(_ now: TimeInterval) {
        guard let since = waitingForBufferSince, let timeout = options.microphoneStartupTimeout,
              now - since >= timeout, isMicrophoneOpen, !isEnding, openIndex == nil else { return }
        guard !retriedCapture else {
            return fail(.invalidConfig("No microphone signal. Check Sound input in System Settings."))
        }
        retriedCapture = true
        closeMicrophone()
        do { try openMicrophone() } catch { fail(ProviderError.from(error)) }
    }

    private func openMicrophone() throws {
        let stream = try audio.start()
        isMicrophoneOpen = true
        if continuous, options.microphoneStartupTimeout != nil { waitingForBufferSince = clock() }
        microphone += 1
        let id = microphone
        listener = Task { [weak self] in
            for await chunk in stream { await self?.append(chunk, from: id) }
            // The microphone stopped on its own, such as an input it could not start again: like a lost connection.
            await self?.microphoneEnded(id)
        }
    }

    private func microphoneEnded(_ id: Int) {
        if id == microphone, !isOver { fail(.invalidConfig("The microphone stopped.")) }
    }

    private func append(_ chunk: Data, from id: Int) { if id == microphone { append(chunk) } }

    private func closeMicrophone() {
        microphone += 1
        listener = nil
        // A newer connection may be using it by now.
        guard isMicrophoneOpen else { return }
        isMicrophoneOpen = false
        audio.stop()
        onLevel(0)
    }

    func finish() {
        guard !isOver, !isEnding else { return }
        guard continuous else {
            guard openIndex != nil, releasedAt == nil else { return }
            admit()
            guard !isOver else { return }
            releasedAt = clock()
            return setStatus(.transcribing)
        }
        isEnding = true
        closeMicrophone()
        recent = []
        endOpenTurn()
        if !utterances.isEmpty { setStatus(.transcribing) }
        drain()
    }

    private func commitOrDrop() {
        guard let i = openIndex else { return }
        if Double(utterances[i].audioBytes) >= options.minCommit * VoiceOptions.bytesPerSecond { commitOpen() } else {
            dropOpen()
            setStatus(.unheard)
        }
    }

    // MARK: Hands-free

    // Every piece of sound goes to the service as it comes. The service says where a sentence starts and ends, and
    // commits it by itself; nothing here decides that from loudness.

    /// About as long as the service takes to hear that speech has started.
    static let handOverSound: TimeInterval = 1

    private func stream(_ chunk: Data) {
        recent.append(chunk)
        recentBytes += chunk.count
        while Double(recentBytes) > Self.handOverSound * VoiceOptions.bytesPerSecond, recent.count > 1 {
            recentBytes -= recent.removeFirst().count
        }
        upload(chunk)
    }

    /// Holds at once, before a word of it is known. One sentence at a time; none starts once the microphone is closed.
    private func turnStarted(_ id: String?) {
        guard !isEnding, openIndex == nil, let id else { return }
        speechStarted()
        if let i = openIndex { utterances[i].itemID = id }
    }

    /// Its transcript has `finalTimeout` from here on.
    private func turnEnded(_ id: String?) {
        guard let i = openIndex, utterances[i].itemID == id else { return }
        endTurn(at: i)
        setStatus(.transcribing)
        drain()
    }

    /// Sound up to here belongs to this sentence, so a new connection never gets it again.
    private func endTurn(at i: Int) {
        (utterances[i].committed, utterances[i].committedAt) = (true, clock())
        (recent, recentBytes) = ([], 0)
    }

    /// An item that did not start as a sentence here is sound after the microphone was closed, or after a commit of its
    /// own ended the sentence before it. Nothing of it counts.
    private func turnCommitted(_ id: String) {
        guard let i = utterances.firstIndex(where: { $0.itemID == id }) else {
            settledItems.insert(id)
            return
        }
        if !utterances[i].committed { endTurn(at: i) }
        utterances[i].confirmed = true
        drain()
    }

    /// The microphone was closed in the middle of a sentence. The service takes a commit while it detects turns itself,
    /// so what was said up to now is that sentence.
    private func endOpenTurn() {
        guard let i = openIndex else { return }
        endTurn(at: i)
        post(TranscriptionProtocol.commit)
    }

    private func handsFreeTick(_ now: TimeInterval) {
        guard !isOver else { return }
        // Music and the like can keep a sentence open for long. What it held goes on; a stop or new words still count.
        if let i = openIndex, !utterances[i].hasWords, !utterances[i].isReleased, now - utterances[i].startedAt >= options.releaseAfter {
            utterances[i].isReleased = true
            target.heardNothing(ticket: utterances[i].ticket)
        }
        if ready, !isEnding, utterances.isEmpty, isSpent { replaceConnection() }
    }

    /// Once, and again only after a while: a connection lost while nothing was said or transcribed. Anything else
    /// that ends a connection may have cost words.
    private func mayConnectAgain(after error: ProviderError) -> Bool {
        guard continuous, ready, !isEnding, utterances.isEmpty, !error.staysUntilFixed else { return false }
        if isSpent { return true }
        return reconnectedAt.map { clock() + asleep() - $0 >= options.reconnectMost } ?? true
    }

    /// Between two sentences a new connection takes over, and the old one is closed. The new one first gets the last
    /// moment of sound since the last sentence ended, in case a sentence was beginning, then everything after; the
    /// microphone stays as it is.
    private func replaceConnection() {
        tasks.forEach { $0.cancel() }
        tasks = []
        outbox?.finish()
        outbox = nil
        socket?.close()
        socket = nil
        (ready, backlog, backlogBytes, unansweredHints, hintsPosted) = (false, [], 0, 0, [])
        let next: any TranscriptionSocket
        do { next = try connect() } catch { return fail(ProviderError.from(error)) }
        use(next)
        session = sessionUpdate(hints: true)
        enqueue(session)
        recent.forEach(upload)
    }

    // MARK: Push to talk

    /// False when this connection cannot take another sentence, or may be gone without a sign.
    @discardableResult
    func beginTalking() throws -> Bool {
        guard !continuous, !isOver, !isEnding else { return false }
        // Pressed again before the last piece of the sentence before was in.
        if releasedAt != nil { endTalking() }
        guard !isOver else { return false }
        guard openIndex == nil else { return true }
        if utterances.isEmpty, isSpent || clock() - heardAt >= options.pingEvery + options.pongWithin { return false }
        (pressedAt, withheld) = (clock(), [])
        // Held before the microphone opens, which can take a while.
        speechStarted()
        do { try openMicrophone() } catch {
            cancelTalking()
            throw error
        }
        microphoneOpenedAt = clock()
        startTimer()
        return true
    }

    func cancelTalking() {
        // What was let go of is a whole sentence already.
        guard !continuous, !isOver, openIndex != nil, releasedAt == nil else { return }
        closeMicrophone()
        withheld = nil
        dropOpen()
        drain()
    }

    var isCatchingTheLastWord: Bool { !isOver && releasedAt != nil }

    func retire() {
        guard !continuous, !isOver else { return }
        cancelTalking()
        isEnding = true
        drain()
    }

    /// A microphone can be slow to open, and a cancel that came meanwhile is handled only after it is. Until it had its
    /// turn, the press may still be a tap.
    private var mayAdmit: Bool {
        let now = clock()
        return now - pressedAt >= options.holdAfter && now - microphoneOpenedAt >= Self.cancelGrace
    }
    static let cancelGrace: TimeInterval = 0.05

    /// It is no tap any more.
    private func admit() {
        guard let sound = withheld else { return }
        withheld = nil
        if let lost { return fail(lost) }
        sendHints()
        sound.forEach(upload)
        setStatus(.speaking)
    }

    private func endTalking() {
        releasedAt = nil
        // Closing some microphones takes long, and the transcript need not wait for it.
        commitOrDrop()
        closeMicrophone()
        drain()
    }

    /// Keeps its place in the order, so the hold it took ends only once the sentences before it are delivered.
    private func dropOpen() {
        guard let i = openIndex else { return }
        if utterances[i].audioBytes > 0 { post(TranscriptionProtocol.clear) }
        if let id = utterances[i].itemID { settledItems.insert(id) }
        (utterances[i].itemID, utterances[i].committed, utterances[i].dropped, utterances[i].result) = (nil, true, true, .empty)
    }

    /// The Mac has slept since it was opened, or it is about to expire.
    private var isSpent: Bool { asleep() - asleepAtStart > 1 || expiresAt - clock() <= options.expiryMargin }

    /// Between two sentences. Asks for a sign of life, and gives the connection up when the last one asked for never came.
    private func keepAlive() {
        guard ready else { return }
        if isSpent { return close() }
        if let pingedAt {
            if clock() - pingedAt >= options.pongWithin { close(.streamEnded) }
            return
        }
        pingedAt = clock()
        socket?.ping { [weak self] error in Task { await self?.pong(error) } }
    }

    private func pong(_ error: Error?) { if let error { connectionLost(error) } else { heard() } }
    private func heard() { (heardAt, pingedAt) = (clock(), nil) }

    /// True when it stays for the transcript of its last sentence. Otherwise it is closed.
    func giveWay() -> Bool {
        guard isEnding, !isOver else {
            abort()
            return false
        }
        isReplaced = true
        return true
    }

    func abort() {
        guard !isOver else { return }
        shutdown()
        setStatus(.off)
        onEvent(.closed)
    }

    private func fail(_ error: ProviderError) {
        guard !isOver else { return }
        // Between two presses nothing is lost with the connection. The next press opens a new one.
        if !continuous, utterances.isEmpty { return close(error) }
        // Nor with a tap or a shortcut. Once it is neither, `admit` says so.
        if withheld != nil, utterances.count == 1 {
            // The first error says why; what follows from it may not.
            if lost == nil { lost = error }
            return
        }
        let held = utterances.last
        shutdown(error)
        // Something the user said may be lost, and it may have been a correction or a stop.
        if let held { target.stop("Voice input failed.", ticket: held.ticket) }
        onEvent(.failed(error))
        setStatus(.failed)
        onEvent(.closed)
    }

    private func close(_ error: ProviderError? = nil) {
        guard !isOver else { return }
        shutdown(error)
        setStatus(.off)
        onEvent(.closed)
    }

    private func shutdown(_ error: ProviderError? = nil) {
        isOver = true
        tasks.forEach { $0.cancel() }
        tasks = []
        timer?.cancel()
        outbox?.finish()
        outbox = nil
        socket?.close()
        closeMicrophone()
        backlog = []
        backlogBytes = 0
        (recent, recentBytes) = ([], 0)
        (withheld, releasedAt) = (nil, nil)
        utterances = []
        onOver(self, error)
        let waiters = overWaiters
        overWaiters = []
        waiters.forEach { $0.resume() }
    }

    func untilOver() async {
        guard !isOver else { return }
        await withCheckedContinuation { overWaiters.append($0) }
    }

    /// `id` names the connection that was lost; nil is the one in use.
    func connectionLost(_ error: Error, on id: Int? = nil) {
        guard !isOver, id == nil || id == connection else { return }
        let mapped = ProviderError.from(error)
        let lost = mapped == .cancelled || mapped == .network ? ProviderError.streamEnded : mapped
        // A connection the Mac slept through, or one about to expire, is replaced anyway; that is no reconnect.
        if mayConnectAgain(after: lost) {
            if !isSpent { reconnectedAt = clock() + asleep() }
            return replaceConnection()
        }
        fail(lost)
    }

    // MARK: Audio

    func append(_ chunk: Data) {
        guard !isOver, !isEnding, !chunk.isEmpty else { return }
        // Digital silence is a valid buffer, including with noise suppression.
        waitingForBufferSince = nil
        onLevel(AudioLevel.rms(chunk))
        guard continuous else {
            guard openIndex != nil else { return }
            if withheld != nil { withheld?.append(chunk) } else { upload(chunk) }
            // Pieces from before the release may still come in after it, so only the time says when the last word is in.
            if releasedAt == nil, mayAdmit { admit() }
            return
        }
        stream(chunk)
    }

    private var openIndex: Int? {
        guard let last = utterances.indices.last, !utterances[last].committed else { return nil }
        return last
    }

    private func speechStarted() {
        guard openIndex == nil else { return }
        let bargeIn = lastAccepted || !utterances.isEmpty
        lastAccepted = false
        // Hold first, without waiting for the network.
        let ticket = target.holdForSpeech()
        utterances.append(Utterance(ticket: ticket, startedAt: clock()))
        if bargeIn { onEvent(.bargeIn) }
        onEvent(.speechStarted)
        if continuous { setStatus(.speaking) }
    }

    private func upload(_ pcm: Data) {
        var item: String?
        if let i = openIndex {
            utterances[i].audioBytes += pcm.count
            // Bind before dispatch. A cancelled hold's late callbacks cannot become the next hold.
            if !continuous, socket is LocalSpeech {
                if utterances[i].itemID == nil { utterances[i].itemID = UUID().uuidString }
                item = utterances[i].itemID
            }
        }
        post(.audio(pcm, item))
        guard !ready else { return }
        backlogBytes += pcm.count
        if Double(backlogBytes) > options.maxBacklog * VoiceOptions.bytesPerSecond { fail(.timeout) }
    }

    private func commitOpen() {
        guard let i = openIndex else { return }
        utterances[i].committed = true
        utterances[i].committedAt = clock()
        post(TranscriptionProtocol.commit)
        setStatus(.transcribing)
        // A final may already have arrived for this sentence before the commit was recorded.
        drain()
    }

    /// Waits for the service to have accepted the session.
    private func post(_ text: String) { post(.control(text)) }
    private func post(_ packet: Packet) { if ready { outbox?.yield(packet) } else { backlog.append(packet) } }

    private func enqueue(_ text: String) {
        guard !isOver else { return }
        outbox?.yield(.control(text))
    }

    // MARK: Server events

    func handle(_ text: String, on id: Int) {
        guard !isOver, id == connection else { return }
        heard()
        guard let event = try? JSONDecoder().decode(TranscriptionProtocol.ServerEvent.self, from: Data(text.utf8)) else { return }
        if let expiry = event.session?.expires_at {
            let left = expiry - Date().timeIntervalSince1970
            // Hands-free replaces a spent connection at once, so an expiry that leaves no time, from a clock that is off,
            // would replace it again and again. It ends no later than the service says anyway, and a loss is bounded.
            if !continuous || left > options.expiryMargin { expiresAt = clock() + left }
        }
        let prefix = TranscriptionProtocol.eventPrefix
        switch event.type {
        case "session.updated":
            guard !ready else {
                unansweredHints = max(unansweredHints - 1, 0)
                return
            }
            ready = true
            for packet in backlog { outbox?.yield(packet) }
            backlog = []
            backlogBytes = 0
            // The service has the waiting sentences only now, so their transcripts have from now on to come.
            for i in utterances.indices where utterances[i].committed { utterances[i].committedAt = clock() }
            onEvent(.connected)
        case "input_audio_buffer.speech_started":
            if continuous { turnStarted(event.item_id) }
        case "input_audio_buffer.speech_stopped":
            if continuous { turnEnded(event.item_id) }
        case "input_audio_buffer.committed":
            guard let id = event.item_id else { return }
            if continuous { turnCommitted(id) } else { confirm(id) }
        case prefix + "snapshot":
            guard let id = event.item_id, let i = openIndex, !settledItems.contains(id),
                  utterances[i].itemID == id || (!continuous && !(socket is LocalSpeech) && utterances[i].itemID == nil),
                  utterances[i].result == nil, !isEnding else { return onEvent(.droppedLate) }
            utterances[i].itemID = id
            let words = event.transcript ?? ""
            utterances[i].partial = words
            if utterances[i].isReleased, utterances[i].hasWords {
                guard let ticket = target.holdAgain(ticket: utterances[i].ticket) else { return }
                utterances[i].ticket = ticket
                utterances[i].isReleased = false
            }
            onEvent(.partial(words))
            // An earlier, unresolved instruction might change the meaning of this one.
            if i == 0 { target.preview(words, ticket: utterances[i].ticket) }
        case prefix + "delta":
            guard let id = event.item_id, let i = index(for: id) else { return onEvent(.droppedLate) }
            utterances[i].partial += event.delta ?? ""
            // A newer sentence already holds everything by itself.
            if utterances[i].isReleased, utterances[i].hasWords, i == utterances.indices.last {
                utterances[i].isReleased = false
                if let ticket = target.holdAgain(ticket: utterances[i].ticket) { utterances[i].ticket = ticket }
            }
            if i == utterances.indices.last { onEvent(.partial(utterances[i].partial)) }
        case prefix + "completed":
            let transcript = (event.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            settle(event.item_id, transcript.isEmpty ? .empty : .text(transcript))
        case prefix + "failed":
            settle(event.item_id, .failed)
        case "error":
            handleError(event.error?.code ?? event.error?.type ?? "")
        default:
            break
        }
    }

    /// The service names items in the order of the commits, so an unknown item belongs to the oldest
    /// sentence that has no name yet. Items already settled are late and get nil.
    private func index(for id: String) -> Int? {
        if let i = utterances.firstIndex(where: { $0.itemID == id }) { return i }
        guard !settledItems.contains(id) else { return nil }
        guard let i = utterances.firstIndex(where: { $0.itemID == nil && $0.result == nil }) else { return nil }
        utterances[i].itemID = id
        return i
    }

    /// Commits are answered in order, so this name is certain. A late fragment of dropped sound may have given the
    /// sentence a wrong one before.
    private func confirm(_ id: String) {
        if let i = utterances.firstIndex(where: { $0.itemID == id }) { return utterances[i].confirmed = true }
        guard !settledItems.contains(id),
              let i = utterances.firstIndex(where: { $0.committed && !$0.confirmed && $0.result == nil }) else { return }
        if let wrong = utterances[i].itemID {
            settledItems.insert(wrong)
            utterances[i].partial = ""
        }
        (utterances[i].itemID, utterances[i].confirmed) = (id, true)
    }

    private func settle(_ id: String?, _ outcome: Outcome) {
        guard let id, let i = index(for: id), utterances[i].result == nil else { return onEvent(.droppedLate) }
        utterances[i].result = outcome
        drain()
    }

    private func handleError(_ code: String) {
        if code.contains("invalid_api_key") { return fail(.unauthorized) }
        if code.contains("insufficient_quota") { return fail(.quotaExceeded) }
        if code.contains("model_not_found") { return fail(.modelNotFound) }
        if !ready, !simplified {
            // Optional hints were refused: drop them once and try again.
            simplified = true
            backlog.removeAll {
                if case .control(let text) = $0 { return hintsPosted.contains(text) }
                return false
            }
            unansweredHints = 0
            session = sessionUpdate(hints: false)
            enqueue(session)
            return
        }
        if code == "input_audio_buffer_commit_empty" {
            // Hands-free commits only a sentence the service has heard begin. The buffer was empty because the service
            // committed it itself, and its own commit and transcript still come, perhaps after this error.
            guard !continuous else { return }
            // A confirmed sentence had sound, so the error is about a later one.
            if let i = utterances.firstIndex(where: { $0.committed && !$0.confirmed && $0.result == nil }) {
                utterances[i].result = .empty
                drain()
            }
            return
        }
        // Answers come in order and the hints go before the sound, so this is about them. Those before still count.
        if unansweredHints > 0 { return unansweredHints -= 1 }
        fail(.invalidResponse("The transcription service reported an error."))
    }

    // MARK: Ordering

    /// Delivers finished sentences strictly in spoken order. A sentence whose final never comes
    /// fails after `finalTimeout` so it cannot hold newer ones back forever.
    private func drain() {
        let now = clock()
        while let head = utterances.first, head.committed {
            var outcome = head.result
            if outcome == nil, ready, now - head.committedAt >= options.finalTimeout {
                // Its late transcript would pass for the next sentence, so push to talk goes on over a new connection.
                if !continuous { return fail(.timeout) }
                outcome = .failed
            }
            guard let outcome else { break }
            utterances.removeFirst()
            if let id = head.itemID { settledItems.insert(id) }
            deliver(head, outcome)
            if isOver { return }
        }
        if utterances.isEmpty {
            if isEnding || lost != nil { return close(lost) }
            setStatus(.listening)
        }
    }

    private func deliver(_ u: Utterance, _ outcome: Outcome) {
        switch outcome {
        case .text(let text):
            let stillSpeaking = continuous && openIndex != nil
            // Let go of as sound without words, and the words come all at once: they hold first, like words that come
            // piece by piece, so nothing older is posted while they are on their way. A newer sentence already holds.
            let ticket = u.isReleased && utterances.isEmpty ? target.holdAgain(ticket: u.ticket) : u.ticket
            // The ticket was taken at this sentence's hold. A stop or newer words in between make the target refuse it.
            let accepted = target.submit(text, stillSpeaking: stillSpeaking, ticket: ticket)
            lastAccepted = accepted
            onEvent(.final(text, accepted: accepted))
        case .empty:
            onEvent(.empty)
            // Sound of a tap or a shortcut was never meant as speech. Words seen in a partial transcript were said, then lost.
            let hadWords = !u.dropped && u.hasWords
            if !u.dropped, !hadWords { setStatus(.unheard) }
            // A newer sentence decides by itself what happens next.
            if utterances.isEmpty {
                if hadWords { target.stop("Speech without recognizable words.", ticket: u.ticket) } else { target.heardNothing(ticket: u.ticket) }
            }
        case .failed:
            // The lost words may have been a correction or a stop, so what was running does not go on.
            onEvent(.failed(.invalidResponse("A sentence could not be transcribed.")))
            target.stop("A sentence could not be transcribed.", ticket: u.ticket)
        }
    }

    // MARK: Timer

    func tick() {
        guard !isOver else { return }
        let now = clock()
        // A press on a connection that is still opening has as long as one that opens its own.
        if !ready, now - max(startedAt, pressedAt) >= options.readyTimeout { return fail(.timeout) }
        if isIdle { return keepAlive() }
        if let releasedAt {
            if now - releasedAt >= options.releaseTail { endTalking() }
        } else if withheld != nil, mayAdmit { admit() }
        drain()
        if continuous, !isOver {
            checkCapture(now)
            if !isOver { handsFreeTick(now) }
        }
    }

    private func setStatus(_ next: VoiceStatus) {
        guard next != status else { return }
        status = next
        // The status is about the microphone, so of an old connection only a loss is news.
        if !isReplaced || next == .failed { onStatus(next) }
    }
}
