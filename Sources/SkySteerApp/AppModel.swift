import AppKit
import Combine
import LiveBrain
import Providers
import SkySteerCore

/// App state. A session is always Execute: it starts only when the user presses Start Now, and every start or end
/// begins a new generation, so anything from an older one is dropped.
@MainActor final class AppModel: ObservableObject {
    enum Mode: Equatable { case idle, live }
    enum Vision: Equatable { case unchecked, checking, passed, failed(String) }
    /// Live capture state of an in-flight spoken utterance, separate from `hud.phase` so noise does not erase status cards.
    enum VoiceActivity: Equatable { case idle, speaking, transcribing }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var hud = HUDState()
    @Published private(set) var behavior = VisiBehavior()
    /// Starts from the model and effort kept from the last launch; setting it in `init` changes nothing else.
    @Published var draft: ProviderDraft { didSet { if draft != oldValue { draftChanged(from: oldValue) } } }
    @Published private(set) var permissions: [Permission: Bool] = [:]
    @Published private(set) var vision: Vision = .unchecked
    /// Coordinate unit detected by the last passed local Check Model; nil whenever the check is not passed.
    @Published private(set) var detectedLocalCoordinates: CoordinateSpace?
    @Published private(set) var notice: String?
    /// Hands-free: the microphone stays open. Only ever the user's own choice, so a session starts without it.
    @Published private(set) var talking = false
    /// The talk key is held, and the microphone open only for as long.
    @Published private(set) var holding = false
    /// The last hold had no words in it.
    @Published private(set) var unheard = false
    /// Talk was pressed or the talk key held, and macOS has not answered the microphone question yet. The microphone is
    /// still closed.
    @Published private(set) var talkPending = false
    @Published private(set) var starting = false
    /// Records subsequent tasks locally while turned on. Stays as the user left it, off until then.
    @Published private(set) var isRecording: Bool
    /// Live microphone RMS level (0...1) while listening.
    @Published private(set) var audioLevel: Double = 0
    /// Whether the user is actively speaking or a spoken utterance is being transcribed.
    @Published private(set) var voiceActivity: VoiceActivity = .idle

    let recording = RecordingSwitch()
    /// Changing it needs no new session: the input monitor reads the setting.
    @Published var talkKey: TalkKey { didSet { (backend.talkKey, talkKeySetting.key) = (talkKey, talkKey) } }
    private let talkKeySetting: TalkKeySetting

    private(set) var generation = 0
    /// The latest request to start a session. One still waiting for a permission is dropped when this moves on.
    private var attempt = 0
    /// The latest model check. Editing the key or model voids an older one, even if the old text comes back.
    private var visionCheck = 0
    /// In-flight Check Model task, cancelled when a new check starts or model settings change.
    private var visionTask: Task<CoordinateSpace, Error>?
    /// The latest press of Talk, on or off. Whatever an older one still delivers is dropped.
    private var talkRequest = 0
    private var live: LiveRun?
    private var opening: Task<LiveRun, Error>?
    private var applicationObserver: AnyCancellable?
    private var handsFreeVoice: VoiceActivity = .idle
    private var heldVoice: VoiceActivity = .idle
    /// The permission the last try to start Execute stopped at.
    private var missingForExecute: Permission?
    /// Asked for since launch and still off. macOS shows its question only once.
    @Published private var refused: Set<Permission> = []
    private let backend: Backend
    /// Keep the exact running instance for this launch. A missing app must
    /// never turn an app-only Start Now into full desktop access.
    @Published private(set) var selectedApplication: NSRunningApplication?
    var applications: [NSRunningApplication] { backend.applications }
    var appPreview: Data? {
        guard let selectedApplication else { return nil }
        return live?.preview(for: selectedApplication)
    }

    func selectApplication(_ app: NSRunningApplication?) {
        guard !starting, !hasLive, selectedApplication != app else { return }
        attempt += 1
        selectedApplication = app
        applicationObserver = nil
        guard app != nil else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        applicationObserver = workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didHideApplicationNotification))
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .receive(on: RunLoop.main)
            .sink { [weak self] app in self?.applicationUnavailable(app) }
    }

    func applicationUnavailable(_ app: NSRunningApplication) {
        guard selectedApplication == app, mode == .live else { return }
        endSession()
        let message = "The selected app closed or was hidden. Show its window and choose it again."
        hud.fail(message)
        notice = message
    }
    /// The status capsule, so a session's model can ask it to move out of the way.
    weak var capsule: LiveCapsule?

    /// Creating the model never asks for a permission, reads the Keychain or opens a connection; `loadSavedKey` reads it.
    init(backend: Backend) {
        self.backend = backend
        draft = ProviderDraft(provider: backend.savedProvider, model: backend.savedModel, effort: backend.savedEffort,
                              localPort: backend.savedLocalPort, localModel: backend.savedLocalModel)
        talkKey = backend.talkKey
        talkKeySetting = TalkKeySetting(backend.talkKey)
        isRecording = backend.recordsSessions
        recording.isOn = isRecording
        speedObserver = NotificationCenter.default.publisher(for: ServiceSpeed.changed)
            .receive(on: RunLoop.main).sink { [weak self] event in
                guard let self, self.draft.provider == .openAI,
                      self.mode == .live || self.vision == .checking || self.vision == .passed else { return }
                self.reportedSpeed = event.object as? String
            }
    }

    @Published private(set) var reportedSpeed: String?
    private var speedObserver: AnyCancellable?
    var speedMismatch: Bool { reportedSpeed != nil && reportedSpeed != draft.speed.label }
    @Published var accountBusy = false
    @Published var catalog: [PlanModel] = []
    private var pendingProbe = SpeedProbe.requested
    private var renewal: Task<Void,Never>?

    func restoreAccess() {
        if let value = UserDefaults.standard.string(forKey: "requestedSpeed"), let speed = ServiceSpeed(rawValue: value) {
            draft.speed = speed
        }
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "claudeAPIModel"), ClaudeModel.offered.contains(where: { $0.id == id }) { draft.claudeAPIModel = id }
        if let effort = defaults.string(forKey: "claudeAPIEffort"), ClaudeModel.efforts.contains(effort) { draft.claudeAPIEffort = effort }
        if defaults.string(forKey: "claudeBilling") == "key" { draft.claudeKeyed = true }
        guard defaults.string(forKey:"billing") != "key" else { return loadSavedKey() }
        draft.plan = true
        guard draft.provider == .openAI else { return }
        if backend.savedEffort == nil && draft.model == OpenAIModel.terra.id { draft.effort = .noReasoning }
        if let saved = PlanStore.load(), let data = Data(base64Encoded:saved),
           let session = try? JSONDecoder().decode(PlanAuth.Session.self,from:data) {
            Task { await connectPlan(saved:session) }
        }
    }

    // MARK: Hearing

    enum HearingKey: Equatable { case none, checking, saved, failed(String) }
    /// The OpenAI key for questions about sound, for a Mac without Codex. It is billed apart from any plan and exists only
    /// because the user has added it for this.
    @Published private(set) var hearingKey = HearingKey.none
    private var hearingCheck = 0
    /// Whether Codex can have sound understood on the user's ChatGPT plan. Nil until it is known.
    @Published private(set) var codex: CodexEars.Status?
    @Published private(set) var checkingCodex = false

    /// Whether a task with these settings could send sound, and whose bill it is on.
    var hears: Bool {
        LiveBrainRun.hearingEnabled && draft.provider != .local && (hearsOnTaskKey || codex == .ready || hearingKey == .saved)
    }
    /// The user already pays for tasks with an OpenAI key, which takes sound too.
    var hearsOnTaskKey: Bool { draft.provider == .openAI && !draft.plan }

    /// Reads the Keychain, so only for a session that starts. The plan before a key, and never a key because the plan has failed: that would bill the user unasked.
    var hearingSource: HearingSource? {
        if hearsOnTaskKey { return nil }
        if codex == .ready { return .codex }
        return hearingKey == .saved ? backend.hearingKey.map(HearingSource.key) : nil
    }

    /// Asks Codex about itself. No model gets a request.
    func checkCodex() async {
        guard !checkingCodex else { return }
        checkingCodex = true
        codex = await backend.codexStatus()
        checkingCodex = false
    }

    func loadHearingKey() { hearingKey = backend.hearingKey == nil ? .none : .saved }

    /// Saved once OpenAI says that the key may use Astra. Asking that costs nothing and sends no content.
    func saveHearingKey(_ text: String, check: (String) async throws -> Void = Hearing.check) async {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, hearingKey != .checking else { return }
        hearingCheck += 1
        let request = hearingCheck
        hearingKey = .checking
        do {
            try await check(key)
            guard request == hearingCheck else { return }
            backend.hearingKey = key
            hearingKey = .saved
        } catch {
            if request == hearingCheck { hearingKey = .failed(Self.describe(error)) }
        }
    }

    func forgetHearingKey() {
        hearingCheck += 1
        backend.hearingKey = nil
        hearingKey = .none
    }

    func usePlan(_ selected: Bool) {
        guard selected != draft.plan, !accountBusy else { return }
        UserDefaults.standard.set(selected ? "plan" : "key",forKey:"billing")
        disconnectPlan(forget:false)
        draft.plan = selected
        if selected { restoreAccess() } else { loadSavedKey() }
    }

    /// Between the Claude plan and an Anthropic key. Nothing but the user's own choice gets here.
    func useClaudeKey(_ selected: Bool) {
        UserDefaults.standard.set(selected ? "key" : "plan", forKey: "claudeBilling")
        if draft.claudeKeyed != selected { draft.claudeKeyed = selected }
    }

    func disconnectPlan(forget: Bool = true) {
        renewal?.cancel()
        catalog = []
        draft.connected = false
        PlanAccess.shared.replace(nil)
        if forget { PlanStore.delete() }
    }

    func connectPlan(saved: PlanAuth.Session? = nil) async {
        guard draft.plan, !accountBusy else { return }
        accountBusy = true
        defer { accountBusy = false }
        let defaults = UserDefaults.standard
        let host = defaults.string(forKey:"planHost") ?? "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(host,forKey:"planHost")
        do {
            var session: PlanAuth.Session
            if let saved {
                session = saved
                if saved.expiry.timeIntervalSinceNow < 120 { session = try await PlanAuth.refresh(saved) }
            } else {
                session = try await PlanAuth.login(host:host,client:defaults.string(forKey:"planClient"),
                                                   subject:defaults.string(forKey:"planSubject"))
            }
            try keep(session)
            defaults.set(session.client,forKey:"planClient")
            defaults.set(session.subject,forKey:"planSubject")
            catalog = try await PlanAuth.models(session)
            if !catalog.contains(where:{ $0.slug == draft.model }) { draft.model = catalog[0].slug }
            draft.connected = true
            notice = nil
            if pendingProbe {
                pendingProbe = false
                notice = "Testing subscription speeds…"
                notice = await SpeedProbe.run(models: catalog.map(\.slug), selected: draft.model)
            }
        } catch {
            disconnectPlan(forget:false)
            notice = error.localizedDescription
        }
    }

    private func keep(_ session: PlanAuth.Session) throws {
        guard PlanStore.save(try JSONEncoder().encode(session).base64EncodedString()) else { throw PlanError.storage }
        PlanAccess.shared.replace(session.access, until:session.expiry)
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for:.seconds(max(5,session.expiry.timeIntervalSinceNow - 120)))
                    let next = try await PlanAuth.refresh(session)
                    guard !Task.isCancelled else { return }
                    try self?.keep(next)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if session.expiry.timeIntervalSinceNow > 20 {
                        try? await Task.sleep(for:.seconds(10))
                        continue
                    }
                    self?.disconnectPlan(forget:false)
                    self?.notice = "ChatGPT session expired. Reconnect in Settings."
                    return
                }
            }
        }
    }

    func loadSavedKey() {
        if draft.usesClaudeKey {
            if draft.claudeKey.isEmpty, let saved = backend.savedKey(for: .claude) { draft.claudeKey = saved }
            return
        }
        guard !draft.plan else { return }
        guard draft.provider == .openAI, draft.key.isEmpty, let saved = backend.savedKey(for: .openAI) else { return }
        draft.key = saved
    }

    var environment: [String: String] { backend.environment }
    var supportsVoice: Bool { draft.supportsVoice }
    var hasLive: Bool { live != nil }
    var canTakeTask: Bool { hasLive }
    /// Glance's animated pointer is hidden while Execute runs if the user chose that.
    var hidesCursorDuringLiveSession: Bool {
        mode == .live && CompatibilitySettings.hideCursorDuringLiveSession
    }
    /// A session that still works is ended first, so its start is never pressed twice by accident.
    var canStart: Bool { vision == .passed && (draft.provider != .local || detectedLocalCoordinates != nil) && !starting && !canTakeTask }
    var hasRequiredAccess: Bool { Permission.required.allSatisfy { permissions[$0] == true } }
    /// The user is busy with Glance, by task or by voice, so nothing may take the keyboard.
    var isBusy: Bool { hud.isActive || talking || talkPending || holding }
    /// Also a paused task can be dropped for good.
    var canStop: Bool { hud.isActive || hud.isResumable || hud.phase == .asking }
    var canContinue: Bool { canTakeTask && hud.isResumable }

    // MARK: Permissions and model check

    @discardableResult
    func check(_ permission: Permission, request: Bool) async -> Bool {
        let granted = await backend.check(permission, request: request)
        permissions[permission] = granted
        if granted { refused.remove(permission) } else if request || backend.isRefused(permission) { refused.insert(permission) }
        return granted
    }

    func wasRefused(_ permission: Permission) -> Bool { refused.contains(permission) }

    /// Looks without prompting, also at what was already known: the user may just be back from System Settings.
    func refreshPermissions() async {
        for permission in Permission.allCases { await check(permission, request: false) }
        if mode == .live, let lost = Permission.required.first(where: { permissions[$0] != true }) {
            // Giving it back later must not bring a session back that the user has not started again.
            endSession()
            notice = "\(lost.title) was turned off, so Execute ended."
        } else if let missing = missingForExecute, permissions[missing] == true, notice == Self.executeNeeds(missing) {
            notice = "\(missing.title) is on. Choose Start Now when you are ready."
        }
    }

    func openSettings(for permission: Permission) {
        backend.openSettings(for: permission)
    }

    /// A session keeps the provider, key, model, port, and effort it started with, so changing any ends it.
    private func draftChanged(from old: ProviderDraft) {
        if draft.provider != old.provider { backend.savedProvider = draft.provider.rawValue }
        if draft.model != old.model || draft.effort != old.effort {
            (backend.savedModel, backend.savedEffort) = (draft.model, draft.effort.rawValue)
        }
        if draft.localPort != old.localPort { backend.savedLocalPort = draft.localPort }
        if draft.localModel != old.localModel { backend.savedLocalModel = draft.localModel }
        if draft.provider != old.provider || draft.localPort != old.localPort || draft.localModel != old.localModel {
            detectedLocalCoordinates = nil
            backend.savedLocalCoordinates = nil
        }
        visionCheck += 1
        attempt += 1
        // The check does not use the effort, so its result still counts and is not paid for twice. One under way is dropped.
        if draft.speed != old.speed { UserDefaults.standard.set(draft.speed.rawValue, forKey: "requestedSpeed") }
        let effortOnly = draft.speed == old.speed && draft.provider == .openAI && old.provider == .openAI
            && draft.plan == old.plan && draft.connected == old.connected && draft.key == old.key && draft.model == old.model
        if !effortOnly || vision == .checking {
            reportedSpeed = nil
            visionTask?.cancel()
            visionTask = nil
            vision = .unchecked
        }
        if mode == .live {
            endSession()
            notice = (effortOnly ? "The reasoning effort changed" : "The model settings changed") + ", so the session ended. "
                + (vision == .passed ? "Choose Start Now to go on." : "Press Check Model, then Start Now.")
        }
        if old.provider != .openAI && draft.provider == .openAI {
            if draft.plan && !draft.connected { restoreAccess() } else { loadSavedKey() }
        }
        if draft.usesClaudeKey && !old.usesClaudeKey { loadSavedKey() }
    }

    /// Changing the effort would throw away a check or a start that is under way, which may have cost money already.
    var canChangeEffort: Bool { vision != .checking && !starting }

    func verifyModel() async {
        reportedSpeed = nil
        visionTask?.cancel()
        visionTask = nil
        visionCheck += 1
        let check = visionCheck
        let current = generation
        switch draft.config(environment: backend.environment) {
        case .failure(let problem):
            if draft.provider == .local {
                detectedLocalCoordinates = nil
                backend.savedLocalCoordinates = nil
            }
            vision = .failed(problem.message)
        case .success(let config):
            if config.provider.isLocal { detectedLocalCoordinates = nil }
            vision = .checking
            let backend = self.backend
            let task = Task { try await backend.checkVision(config) }
            visionTask = task
            let outcome: Vision
            let detected: CoordinateSpace?
            do {
                let coordinates = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                outcome = .passed
                detected = config.provider.isLocal ? coordinates : nil
            } catch {
                outcome = .failed("\(Self.describe(error)).")
                detected = nil
            }
            guard check == visionCheck else { return }
            visionTask = nil
            vision = outcome
            if outcome == .passed {
                if let detected {
                    detectedLocalCoordinates = detected
                    backend.savedLocalCoordinates = detected.rawValue
                }
                // Only a pasted key that works is kept; one from the launch environment stays there.
                let typed = draft.typedKey
                if config.provider.requiresKey, !typed.isEmpty, typed == config.apiKey { backend.saveKey(typed, for: draft.provider) }
                if config.provider.supportsWarmUp, current == generation { backend.prime(config) }
            } else {
                if config.provider.isLocal {
                    detectedLocalCoordinates = nil
                    backend.savedLocalCoordinates = nil
                }
                if mode == .live {
                    endSession()
                    notice = "The model check failed, so Execute ended."
                }
            }
        }
    }

    // MARK: Session

    /// The one way to real input, and always the user's own press. Whether Execute is now running because of this call.
    @discardableResult
    func startExecute() async -> Bool {
        guard !starting, !canTakeTask else { return false }
        attempt += 1
        let request = attempt
        guard case .success = draft.config(environment: backend.environment) else {
            notice = "Connect a model first."
            return false
        }
        guard visionPassed() else { return false }
        if let app = selectedApplication, !applications.contains(app) {
            notice = "The selected app is unavailable. Show its window and choose it again."
            return false
        }
        // One question per press: macOS shows each in its own window, and two at once hide each other.
        for permission in Permission.required {
            let granted = await check(permission, request: false)
            guard request == attempt else { return false }
            if granted { continue }
            await check(permission, request: true)
            guard request == attempt else { return false }
            missingForExecute = permission
            notice = Self.executeNeeds(permission)
            return false
        }
        // Another check may have started while macOS was asking.
        guard visionPassed(),
              case .success(let config) = draft.config(environment: backend.environment,
                                                       localCoordinates: detectedLocalCoordinates ?? .standard) else {
            return false
        }
        let current = beginGeneration(.live)
        starting = true
        let callbacks = LiveCallbacks(
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event, generation: current) } }
            },
            onCaptureStopped: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureStopped(generation: current) } }
            },
            onTalkKey: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.talkKey(event, generation: current) } }
            },
            onAudioLevel: { [weak self] level in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiveAudioLevel(level, generation: current) } }
            })
        do {
            let session = LiveRequest(config: config, recording: recording, talkKey: talkKeySetting,
                                      capsule: capsule, application: selectedApplication,
                                      hearing: hears ? hearingSource : nil)
            let start = Task { [backend] in
                try Task.checkCancellation()
                return try await backend.makeLive(session, callbacks: callbacks)
            }
            opening = start
            let run = try await start.value
            guard current == generation else {
                await run.shutdown()
                return false
            }
            opening = nil
            live = run
            starting = false
            return true
        } catch {
            guard current == generation else { return false }
            opening = nil
            starting = false
            mode = .idle
            if let problem = error as? WorkspaceError {
                notice = problem.message
            } else if selectedApplication != nil, error as? Rejection == .unknownTarget {
                notice = "Show a window of the selected app and choose it again."
            } else {
                notice = "Could not start: \(Self.describe(error))."
            }
            return false
        }
    }

    private func visionPassed() -> Bool {
        if vision == .passed, draft.provider != .local || detectedLocalCoordinates != nil { return true }
        notice = "Choose Check Model first."
        return false
    }

    /// Stops the old session and voids its callbacks and voice.
    private func beginGeneration(_ next: Mode) -> Int {
        generation += 1
        attempt += 1
        opening?.cancel()
        opening = nil
        closeTalk()
        if let old = live {
            live = nil
            old.sessionWillEnd()
            Task { await old.shutdown() }
        }
        hud = HUDState()
        behavior = VisiBehavior()
        voiceFailed = false
        (holding, unheard) = (false, false)
        (handsFreeVoice, heldVoice, voiceActivity) = (.idle, .idle, .idle)
        audioLevel = 0
        starting = false
        missingForExecute = nil
        notice = nil
        mode = next
        return generation
    }

    func endSession() {
        _ = beginGeneration(.idle)
    }

    func toggleRecording() {
        isRecording.toggle()
        (recording.isOn, backend.recordsSessions) = (isRecording, isRecording)
    }

    // MARK: Tasks

    nonisolated static let captureNotice = "Screen capture stopped. Choose Start Now to go on."
    nonisolated static let localVoiceNotice = "Voice is not available with a local model. You can still type."

    static func executeNeeds(_ permission: Permission) -> String {
        "Execute needs \(permission.title). Allow Glance in System Settings > Privacy & Security, then choose Start Now again."
    }

    /// The user is about to type or say a task.
    func primeForTask() {
        live?.openConnection()
        guard hasLive, vision == .passed,
              case .success(let config) = draft.config(environment: backend.environment),
              config.provider.supportsWarmUp else { return }
        backend.prime(config)
    }

    func submitTask(_ raw: String, sentAt: Double = nowMs()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        unheard = false
        guard let live, mode == .live else {
            notice = "Choose Start Now in Settings first."
            return
        }
        live.submit(text, sentAt: sentAt)
    }

    /// Ends the task. The microphone and the session have their own buttons.
    func stop() {
        // Also drops a start that is still waiting for a permission.
        attempt += 1
        unheard = false
        guard live != nil else { return }
        live?.stop()
        behavior = VisiBehavior()
        hud.stoppedByUser()
    }

    /// Only ever the user's own press. The task goes on from a new picture and from what it has done; nothing queued
    /// before is restored and nothing is sent twice.
    func continueTask() {
        guard canContinue else { return }
        unheard = false
        live?.continueTask()
    }

    /// The task field opens while a task runs: the keyboard and mouse are the user's until they send or continue.
    func pauseForTyping() {
        unheard = false
        if hud.isActive { live?.pauseForTyping() }
    }

    enum AvatarAction: String {
        case settings = "Open Settings"
        case listen = "Turn on hands-free"
        case mute = "Turn off hands-free"
        case cancel = "Cancel microphone request"
        case type = "Type a task"
        case held = "Release the talk key to finish"
    }

    @Published private var voiceFailed = false

    var avatarAction: AvatarAction {
        guard canTakeTask else { return .settings }
        if holding { return .held }
        if talkPending { return .cancel }
        if talking { return .mute }
        if !supportsVoice || wasRefused(.microphone) || voiceFailed { return .type }
        return .listen
    }

    func toggleTalk() async {
        if talking || talkPending { return closeTalk() }
        guard let live, mode == .live else {
            notice = "Choose Start Now in Settings first. Talk needs a running session."
            return
        }
        guard draft.supportsVoice else {
            notice = Self.localVoiceNotice
            return
        }
        guard let key = draft.provider.usesAgentCLI ? "" : draft.resolvedKey(environment: backend.environment) else {
            notice = "Connect your model first. You can still type."
            return
        }
        let session = attempt
        talkRequest += 1
        let request = talkRequest
        talkPending = true
        var microphone = await check(.microphone, request: false)
        // A second press or the end of the session while macOS was asking keeps the microphone closed.
        guard request == talkRequest else { return }
        if !microphone {
            microphone = await check(.microphone, request: true)
            guard request == talkRequest else { return }
        }
        talkPending = false
        guard session == attempt else { return }
        guard microphone else {
            notice = "Microphone access is off. You can still type a task."
            return
        }
        primeForTask()
        voiceFailed = false
        talking = true
        do {
            try await live.startVoice(apiKey: key) { [weak self] status in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.voice(status, request: request) } }
            }
        } catch {
            guard request == talkRequest else { return }
            voidTalk()
            voiceFailed = true
            notice = "Talk could not start: \(Self.describe(error)). You can still type."
        }
    }

    /// Turns Talk off at once, also while it is still waiting or opening.
    private func closeTalk() {
        guard talking || talkPending else { return }
        voidTalk()
        live?.stopVoice()
    }

    /// Nothing an earlier press of Talk still delivers counts from here on.
    private func voidTalk() {
        talkRequest += 1
        talkPending = false
        handsFreeVoice = .idle
        syncVoiceActivity()
        guard talking else { return }
        talking = false
        if !holding { audioLevel = 0 }
        hud.voice(listening: false)
    }

    private func syncVoiceActivity() {
        let next: VoiceActivity
        if handsFreeVoice == .speaking || heldVoice == .speaking {
            next = .speaking
        } else if handsFreeVoice == .transcribing || heldVoice == .transcribing {
            next = .transcribing
        } else {
            next = .idle
        }
        if next == .speaking, voiceActivity != .speaking {
            behavior.listen(interrupting: [.planning, .checking, .blocked].contains(hud.phase),
                            now: ProcessInfo.processInfo.systemUptime)
        }
        if voiceActivity != next { voiceActivity = next }
    }

    // MARK: Talk key

    private func talkKey(_ event: TalkKeyEvent, generation: Int) {
        guard generation == self.generation, hasLive else { return }
        switch event {
        case .voice(let status): held(status)
        case .toggleHandsFree: Task { await toggleTalk() }
        case .needsMicrophone: Task { await askForMicrophone(generation: generation) }
        case .unavailable: notice = Self.localVoiceNotice
        case .failed(let error): notice = "The microphone could not start: \(Self.describe(error)). You can still type."
        }
    }

    private func held(_ status: VoiceStatus) {
        if status == .unheard {
            unheard = true
            return
        }
        let wasHolding = holding
        let wasHeard = heldVoice != .idle
        holding = status == .speaking
        switch status {
        case .speaking: heldVoice = .speaking
        case .transcribing: heldVoice = .transcribing
        case .listening, .off, .failed: heldVoice = .idle
        case .unheard: break
        }
        syncVoiceActivity()
        if holding {
            // Whatever kept the microphone closed before is over.
            (unheard, notice) = (false, nil)
            refused.remove(.microphone)
            // The question macOS may still show is answered: the microphone works.
            if talkPending { voidTalk() }
            if !hud.isActive { primeForTask() }
            hud.voice(listening: true)
        } else {
            if wasHolding, !talking { audioLevel = 0 }
            // Listening lasts while the words are still being transcribed; a covered card comes back once the voice is over.
            if wasHeard, heldVoice == .idle { hud.voice(listening: false) }
        }
        if status == .failed { notice = "Voice stopped. Hold \(talkKey.name) to try again, or type." }
    }

    /// Shares the pending state of `toggleTalk`, so there is one question at a time and a press of Talk or the end of the
    /// session takes it back.
    private func askForMicrophone(generation: Int) async {
        // The session may have ended between the hold and this.
        guard generation == self.generation, hasLive, !talking, !talkPending else { return }
        talkRequest += 1
        let request = talkRequest
        talkPending = true
        let granted = await check(.microphone, request: true)
        guard request == talkRequest else { return }
        talkPending = false
        // A hold that already has the microphone needs no advice.
        guard !holding else { return }
        notice = granted ? "Microphone access is on. Hold \(talkKey.name) and speak."
            : "Microphone access is off. You can still type a task."
    }

    /// What went wrong with the last hold. How to talk is on the microphone button.
    var talkHint: String? { unheard && !talking ? "No words heard. Try again." : nil }

    /// The only way a saved key is removed. The other company's key stays.
    func forgetKey() {
        if draft.usesClaudeKey {
            draft.claudeKey = ""
            return backend.deleteKey(for: .claude)
        }
        draft.key = ""
        backend.deleteKey(for: .openAI)
    }

    // MARK: Callbacks

    func receive(_ event: LabEvent, generation: Int) {
        guard generation == self.generation else { return }
        behavior.apply(event, after: hud, now: ProcessInfo.processInfo.systemUptime)
        hud.apply(event)
        // Taking over or stopping a task leaves the microphone as it is. Without the monitor no words can act any more.
        if event.reason == .listeningLost, talking { closeTalk() }
    }

    func receiveAudioLevel(_ level: Double, generation: Int) {
        guard generation == self.generation else { return }
        guard talking || holding else {
            if audioLevel != 0 { audioLevel = 0 }
            return
        }
        audioLevel = level.isFinite ? min(max(level, 0), 1) : 0
    }

    private func voice(_ status: VoiceStatus, request: Int) {
        guard request == talkRequest else { return }
        switch status {
        case .listening:
            handsFreeVoice = .idle
            syncVoiceActivity()
            // It follows sound without words too, so a card that sound covered comes back.
            hud.voiceWaiting()
        case .speaking:
            handsFreeVoice = .speaking
            syncVoiceActivity()
            hud.voice(listening: true)
        case .transcribing:
            handsFreeVoice = .transcribing
            syncVoiceActivity()
        case .off:
            talking = false
            handsFreeVoice = .idle
            syncVoiceActivity()
            if !holding { audioLevel = 0 }
            hud.voice(listening: false)
        case .failed:
            talking = false
            handsFreeVoice = .idle
            syncVoiceActivity()
            if !holding { audioLevel = 0 }
            hud.voice(listening: false)
            voiceFailed = true
            notice = "Voice stopped. You can type instead."
        case .unheard: break
        }
    }

    func dismissNotice() { notice = nil }

    /// The user has gone to Settings, where the notice says the same.
    func dismissFailure() { if mode == .idle { hud = HUDState() } }

    func captureStopped(generation: Int) {
        guard generation == self.generation, mode == .live else { return }
        // The whole session ends, with Talk and whatever still waits to start, so nothing can work on the last picture.
        endSession()
        hud.fail(Self.captureNotice)
        notice = Self.captureNotice
    }

    static func describe(_ error: Error) -> String {
        if let rejection = error as? Rejection { return rejection.userText.trimmingCharacters(in: .punctuationCharacters) }
        return (error as NSError).localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}
