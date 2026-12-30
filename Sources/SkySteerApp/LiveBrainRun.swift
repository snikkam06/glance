import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore

/// Connects the takeover monitor and voice input to the live brain. Both call in from their own threads,
/// so every call first advances the brain's gate under its lock, which voids older posts at once, and then
/// hands the rest to the brain on the main actor. Another sentence can supersede input without
/// erasing earlier words. Stop, takeover and explicit replacement discard the old words too.
final class LiveBridge: TakeoverTarget, SpeechTarget, @unchecked Sendable {
    let gate: LiveGate
    private let lock = NSLock()
    private var hearing = true
    private var stopReason = Rejection.cancelled
    private var onTalk: (@Sendable (TalkGesture) -> Void)?
    private let main: @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void

    private let actWhileSpeaking: @Sendable () -> Bool

    init(gate: LiveGate, actWhileSpeaking: @escaping @Sendable () -> Bool = { false }, main: @escaping @Sendable (@escaping @MainActor (LiveBrain) -> Void) -> Void) {
        self.actWhileSpeaking = actWhileSpeaking
        self.gate = gate
        self.main = main
    }

    /// Off once the session ends: nothing hands-free hears then can act any more. The talk key has its own microphone.
    func setHearing(_ on: Bool) { lock.withLock { hearing = on } }

    var lastStop: Rejection { lock.withLock { stopReason } }
    func note(_ reason: Rejection) { lock.withLock { stopReason = reason } }

    func setTalk(_ take: (@Sendable (TalkGesture) -> Void)?) { lock.withLock { onTalk = take } }
    func talk(_ gesture: TalkGesture) { lock.withLock { onTalk }?(gesture) }

    // MARK: Takeover

    /// Speech that could not be understood. Typed words, Continue or a stop since then have already replaced it, and a
    /// microphone that has been closed has nothing more to say.
    func stop(_ reason: String, ticket: Int?) { stop(reason, ticket: ticket, byKey: false) }
    func stop(_ reason: String, ticket: Int?, byKey: Bool) {
        halt(.speechLost) { byKey || hearing ? ticket.flatMap(gate.stop(losing:)) : nil }
    }

    /// Sound without words. What it held goes on, unless a stop, newer words or a closed microphone came first.
    func heardNothing(ticket: Int?) { heardNothing(ticket: ticket, byKey: false) }
    func heardNothing(ticket: Int?, byKey: Bool) {
        let released = lock.withLock { byKey || hearing ? ticket.flatMap(gate.release(holding:)) : nil }
        if let released { main { $0.resumeAfterNoise(ticket: released) } }
    }

    /// The user takes over, or the monitor is lost. While nothing is said or runs there is nothing to take over.
    func stop(_ reason: String) {
        let rejection = Rejection(rawValue: reason) ?? .cancelled
        halt(rejection) { rejection.isTakeover ? gate.takeOver(escape: rejection == .takeoverEscape) : gate.advance(stop: true) }
    }

    /// The gate decides and moves in one step of its own. This lock is always taken before the gate's, never inside it.
    private func halt(_ reason: Rejection, _ move: () -> Int?) {
        let stopped = lock.withLock { () -> Int? in
            guard let next = move() else { return nil }
            stopReason = reason
            return next
        }
        if let stopped { main { $0.stopTask(reason, advance: false, ticket: stopped) } }
    }

    // MARK: Speech

    var speechTicket: Int { gate.ticket }

    func holdForSpeech() -> Int? { holdForSpeech(byKey: false) }
    func holdForSpeech(byKey: Bool) -> Int? { hold(byKey: byKey) { gate.advance(held: true) } }
    func holdAgain(ticket: Int?) -> Int? { holdAgain(ticket: ticket, byKey: false) }
    func holdAgain(ticket: Int?, byKey: Bool) -> Int? { hold(byKey: byKey) { ticket.flatMap(gate.hold(again:)) } }

    private func hold(byKey: Bool, _ move: () -> Int?) -> Int? {
        let held = lock.withLock { () -> Int? in
            guard byKey || hearing, let next = move() else { return nil }
            return next
        }
        guard let next = held else { return nil }
        main { $0.holdForSpeech(ticket: next) }
        return next
    }

    func preview(_ text: String, ticket: Int?) { preview(text, ticket: ticket, byKey: false) }
    func preview(_ text: String, ticket: Int?, byKey: Bool) {
        guard let ticket, let revision = lock.withLock({ byKey || hearing ? gate.reviseSpeech(ticket) : nil }) else { return }
        guard actWhileSpeaking() else { return }
        main { $0.previewSpeech(text, ticket: ticket, revision: revision) }
    }

    func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool { submit(text, ticket: ticket, byKey: false) }
    func submit(_ text: String, ticket: Int?, byKey: Bool) -> Bool {
        enum Action { case ignore, earlier(Int), words(Int) }
        let action: Action = lock.withLock {
            guard byKey || hearing, let ticket else { return .ignore }
            if let next = gate.advance(from: ticket, accept: true) { return .words(next) }
            // Stopped or replaced since: gone, and the user has been told then. Otherwise the user is already saying the
            // next sentence, and both count.
            return gate.isDiscarded(ticket) ? .ignore : .earlier(ticket)
        }
        switch action {
        case .ignore: return false
        case .earlier(let ticket): main { $0.hearEarlierVoice(text, ticket: ticket) }
        case .words(let next):
            let enabled = actWhileSpeaking()
            main { $0.hearVoice(text, ticket: next, original: ticket, enabled: enabled) }
        }
        return true
    }
}

/// A live session: local screen capture, the live brain, the takeover monitor and real input.
@MainActor final class LiveBrainRun: LiveRun {
    private let brain: LiveBrain
    private let bridge: LiveBridge
    private let screen: LiveScreen
    private var workspace: IndependentWorkspace?
    private let takeover: Takeover?
    private let makeVoice: MakeVoice
    private let supportsVoice: Bool
    /// Hands-free.
    private var voice: VoiceInput?
    private var hold: HoldToTalk?
    /// The latest start or close of voice. A start that finds a newer one gives up.
    private var voiceRequest = 0
    /// Hands-free turned off, with sentences still on their way. Kept until it is over, so they arrive.
    private var finishing: [VoiceInput] = []
    /// Closes every microphone taken away so far, in order, and waits for what they still deliver.
    private var closing: Task<Void, Never>?
    private var closed = false
    /// Typed words that are still waiting for the keyboard to be back with the user's app.
    private var waitingForFocus: (ticket: Int, text: String, at: Double)?

    typealias MakeVoice = @MainActor (any SpeechTarget, String, @escaping @Sendable (VoiceStatus) -> Void) -> VoiceInput

    static func sessionOptions(config: ProviderConfig, fullDesktop: Bool) -> LiveOptions {
        var options = LiveOptions(config: config)
        options.alignMenuPointer = fullDesktop &&
            (UserDefaults.standard.object(forKey: "alignMenuPointer") as? Bool ?? true)
        options.adaptiveReasoning = config.provider == .openAI && config.apiKey == PlanAccess.reference &&
            UserDefaults.standard.bool(forKey: "adaptiveReasoning")
        options.liveMode = config.offersLiveMode &&
            (UserDefaults.standard.object(forKey: "liveMode") as? Bool ?? true)
        options.humanizeInput = CompatibilitySettings.humanizesInput
        options.typingWPM = { CompatibilitySettings.typingWPM }
        options.pointerSpeed = { CompatibilitySettings.pointerSpeed }
        options.recovers = true
        return options
    }

    static let hearingSetting = "hearMac"
    static var hearingEnabled: Bool { UserDefaults.standard.object(forKey: hearingSetting) as? Bool ?? true }

    /// How a session has its questions about sound answered, or nil when it cannot hear. The key that already pays for the
    /// tasks takes sound too. Otherwise it is what the user has set up, which `AppModel` chooses.
    static func hearing(config: ProviderConfig, enabled: Bool, source: HearingSource?, sound: SoundBuffer) -> Hearing? {
        guard enabled, !config.provider.isLocal else { return nil }
        if config.provider == .openAI, !config.usesSubscription {
            return config.apiKey.map { Hearing(key: $0, sound: sound, sharesTaskKey: true) }
        }
        switch source {
        case .codex: return Hearing(codex: CodexEars(), sound: sound, sharesTaskKey: config.provider == .openAI)
        case .key(let key): return key.isEmpty ? nil : Hearing(key: key, sound: sound, sharesTaskKey: false)
        case nil: return nil
        }
    }

    static func make(config: ProviderConfig, recording: RecordingSwitch = RecordingSwitch(),
                     talkKey: TalkKeySetting = TalkKeySetting(), capsule: LiveCapsule? = nil,
                     application: NSRunningApplication? = nil, hearing source: HearingSource? = nil,
                     callbacks: LiveCallbacks) async throws -> LiveBrainRun {
        let key = config.apiKey ?? ""
        if config.provider.requiresKey, key.isEmpty { throw Rejection.unavailable }
        // Do not start a new capture while the previous session is still
        // moving windows, even when switching back to the full desktop.
        if IndependentWorkspace.needsRestoration {
            await IndependentWorkspace.finishRestoring()
            try Task.checkCancellation()
            guard !IndependentWorkspace.needsRestoration else { throw WorkspaceError.busy }
        }
        let gate = LiveGate()
        let screen = Self.screen(closing: gate, onFailure: callbacks.onCaptureStopped)
        var options = sessionOptions(config: config, fullDesktop: application == nil)
        let actWhileSpeaking: @Sendable () -> Bool = {
            config.provider.supportsPreviews && (UserDefaults.standard.object(forKey: "incrementalVoice") as? Bool ?? true)
        }
        options.previews = actWhileSpeaking()
        let hearing = hearing(config: config, enabled: hearingEnabled, source: source, sound: screen.sound)
        let workspace: IndependentWorkspace?
        if let application { workspace = try await IndependentWorkspace.open(application: application) }
        else { workspace = nil }
        let displayID = workspace?.displayID
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await screen.start(observe: options.liveMode, sound: hearing != nil, application: application, displayID: displayID)
                try Task.checkCancellation()
            } onCancel: {
                gate.close()
                Task { @MainActor in workspace?.restore() }
            }
        } catch {
            workspace?.restore()
            await screen.stop()
            throw error
        }
        let sink = EventSink(application: application, displayID: displayID, humanizeInput: options.humanizeInput),
            log = try? LiveRunLog()
        let recorder = SessionRecorder(toggle: recording, trace: log?.path, build: BuildInfo.revision, model: config.model)
        let connect: (@Sendable () throws -> any ResponsesChannel)?
        if config.provider.usesWebSocket {
            connect = { try ResponsesSocket(apiKey: key) }
        } else {
            connect = nil
        }
        let desktop = SystemDesktop(capsule: capsule, application: application, displayID: displayID)
        let brain = LiveBrain(options: options, key: key, frames: screen, desktop: desktop,
                              sink: sink, gate: gate, log: log, onEvent: callbacks.onEvent,
                              connect: connect, recorder: recorder, performance: options.liveMode ? .shared : nil,
                              hearing: hearing,
                              agent: { try AgentProcess(provider: config.provider, model: config.model, thinking: config.thinking,
                                                       instructions: $0) })
        let box = WeakBrain(brain)
        let bridge = LiveBridge(gate: brain.gate, actWhileSpeaking: actWhileSpeaking) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let brain = box.brain { work(brain) } } }
        }
        // No real input until the takeover monitor is listening and has seen the user.
        let takeover = Takeover()
        do { try takeover.start(target: bridge, sink: sink, talkKey: talkKey) } catch {
            workspace?.restore()
            await screen.stop()
            throw error
        }
        brain.start()
        if config.provider.supportsWarmUp {
            WarmUp.run(config) { brain.prime() }
        }
        let onLevel = callbacks.onAudioLevel
        let run = LiveBrainRun(brain: brain, bridge: bridge, screen: screen, takeover: takeover,
                               supportsVoice: config.provider.supportsVoice) { [pid = application?.processIdentifier] target, key, status in
            VoiceInput(target: target, apiKey: key, options: SpeechHints.options(application: pid), onStatus: status, onLevel: onLevel)
        }
        run.workspace = workspace
        if config.provider.supportsVoice {
            run.listenToTalkKey(apiKey: key, log: log, mayListen: { Permissions.mayUseMicrophone }, notify: callbacks.onTalkKey)
        } else {
            // Local mode never opens OpenAI transcription; notify only on a real hold release or double tap.
            let notify = callbacks.onTalkKey
            bridge.setTalk { gesture in
                if gesture == .released || gesture == .doubleTapped { notify(.unavailable) }
            }
        }
        return run
    }

    /// Connects to the transcription service at once if the microphone is allowed, but opens none before the key is held.
    func listenToTalkKey(apiKey: String, log: LiveRunLog?, mayListen: @escaping @Sendable () -> Bool,
                         notify: @escaping @Sendable (TalkKeyEvent) -> Void) {
        let speech = HeldSpeech(bridge: bridge, log: log)
        let input = makeVoice(speech, apiKey) { notify(.voice($0)) }
        let hold = HoldToTalk(input: input, speech: speech, mayListen: mayListen, log: log, notify: notify)
        self.hold = hold
        bridge.setTalk { [weak hold] in hold?.take($0) }
    }

    /// A lost capture ends all input on its own thread, before the app hears of it.
    static func screen(closing gate: LiveGate, onFailure: @escaping @Sendable () -> Void) -> LiveScreen {
        LiveScreen {
            gate.close()
            onFailure()
        }
    }

    private final class WeakBrain: @unchecked Sendable {
        weak var brain: LiveBrain?
        init(_ brain: LiveBrain) { self.brain = brain }
    }

    /// Tests pass a voice without a microphone or network.
    init(brain: LiveBrain, bridge: LiveBridge, screen: LiveScreen, takeover: Takeover?, supportsVoice: Bool = true,
         makeVoice: @escaping MakeVoice = { VoiceInput(target: $0, apiKey: $1, onStatus: $2) }) {
        (self.brain, self.bridge, self.screen, self.takeover, self.supportsVoice) = (brain, bridge, screen, takeover, supportsVoice)
        self.makeVoice = makeVoice
    }

    func submit(_ text: String, sentAt: Double = nowMs()) {
        guard !closed else { return }
        // Talk stays as the user left it. What was said before is void by its ticket, also when its end arrives later.
        // Old actions stop here, and a stop or takeover from now on also drops these words.
        if let prior = waitingForFocus, brain.gate.isCurrent(prior.ticket) {
            // Both sends count even if focus has not yet returned after the first one.
            let sent = Sent(at: prior.at, waitMs: nowMs() - prior.at, focusReady: false)
            brain.hearEarlier(text: prior.text, ticket: prior.ticket, sent: sent)
        }
        let ticket = brain.holdForTyping()
        waitingForFocus = (ticket, text, sentAt)
        // The first look has to see the app the user means, with the keyboard back in it.
        let start = nowMs()
        Task {
            let ready = await brain.waitForFocus(sentAt: start, ticket: ticket)
            guard waitingForFocus?.ticket == ticket else { return }
            waitingForFocus = nil
            let sent = Sent(at: sentAt, waitMs: nowMs() - sentAt, focusReady: ready)
            guard !closed else { return brain.logDropped(sent, .cancelled) }
            guard let next = brain.gate.advance(from: ticket, accept: true) else {
                // A stop has to be shown.
                if brain.gate.wasStopped(since: ticket) { brain.reportDropped(bridge.lastStop, sent: sent) }
                // The user pressed Talk right after Send and is already speaking: both count.
                else { brain.hearEarlier(text: text, ticket: ticket, sent: sent) }
                return
            }
            brain.hear(text: text, ticket: next, sent: sent)
        }
    }

    func stop() { end(.cancelled) }
    func openConnection() { if !closed { brain.openConnection() } }
    func pauseForTyping() { if brain.isTaskOpen { end(.typing) } }
    /// Words just sent go on with the paused task themselves.
    func continueTask() { if !closed, waitingForFocus == nil { brain.continueTask() } }

    private func end(_ reason: Rejection) {
        bridge.note(reason)
        brain.stopTask(reason)
    }

    func startVoice(apiKey: String, onStatus: @escaping @Sendable (VoiceStatus) -> Void) async throws {
        guard supportsVoice else { throw ProviderError.invalidConfig("Voice is not available with a local model.") }
        stopVoice()
        let request = voiceRequest, hold = hold
        // Every older microphone is closed before the new one opens, and before anything said counts again.
        await hold?.handOver(to: request)
        await closing?.value
        guard request == voiceRequest, !closed else {
            // The close may have come before the key was handed over.
            hold?.handsFreeEnded(request)
            throw CancellationError()
        }
        bridge.setHearing(true)
        let input = makeVoice(bridge, apiKey) { [weak self] status in
            if status == .failed {
                hold?.handsFreeEnded(request)
                // It is over, so a later start or close must not take it for a microphone in the middle of a sentence.
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.voiceRequest == request { self?.voice = nil } } }
            }
            onStatus(status)
        }
        voice = input
        do { try await input.start(continuous: true) } catch {
            if voice === input { closeVoice() }
            throw error
        }
        guard request == voiceRequest else {
            // Closed while it was opening; the close may have come before there was anything to close.
            await input.abort()
            throw CancellationError()
        }
    }

    /// Turning hands-free off closes its microphone at once. A sentence said before, also one still being said then, is
    /// delivered as usual, so the task it changes does not wait for it in vain; nothing said afterwards is heard.
    func stopVoice() { closeVoice(finishing: true) }

    /// `finishing: false`: nothing said counts from here on, and every microphone closes right after, also one that
    /// is still delivering.
    private func closeVoice(finishing: Bool = false) {
        let request = voiceRequest, hold = hold
        voiceRequest += 1
        if !finishing {
            bridge.setHearing(false)
            for input in self.finishing { Task { await input.abort() } }
        }
        guard let input = voice else { return hold?.handsFreeEnded(request) ?? () }
        voice = nil
        if finishing { self.finishing.append(input) }
        let earlier = closing
        closing = Task {
            await earlier?.value
            if finishing { await input.finishSpeaking() } else { await input.abort() }
            // The key may have the microphone back before the last transcript is in.
            hold?.handsFreeEnded(request)
            await input.untilOver()
            self.finishing.removeAll { $0 === input }
        }
    }

    func preview(for app: NSRunningApplication) -> Data? {
        guard !closed, !app.isTerminated, !app.isHidden, let workspace,
              let frame = screen.latest, frame.geometry.applicationPID == app.processIdentifier,
              frame.geometry.display == workspace.bounds else { return nil }
        return frame.jpeg
    }

    func sessionWillEnd() {
        stop()
        if let workspace {
            brain.gate.close()
            workspace.restore()
            self.workspace = nil
        }
    }

    func shutdown() async {
        guard !closed else { return }
        closed = true
        brain.shutdown()
        takeover?.stop()
        workspace?.restore()
        workspace = nil
        closeVoice()
        bridge.setTalk(nil)
        await hold?.close()
        await closing?.value
        await screen.stop()
    }
}
