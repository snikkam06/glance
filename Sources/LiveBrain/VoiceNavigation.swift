import Foundation
import SkySteerCore

/// The only grammar allowed to commit while speech is unfinished. No arbitrary
/// URLs, keyboard text, coordinates, or model output enter this path.
enum VoiceNavigation: Equatable {
    case app(String), site(String), tab, back, forward, scroll(LiveCommand.Direction)

    static let apps = [
        "safari": "Safari", "chrome": "Google Chrome", "google chrome": "Google Chrome",
        "firefox": "Firefox", "arc": "Arc", "brave": "Brave Browser", "edge": "Microsoft Edge",
        "finder": "Finder", "notes": "Notes", "messages": "Messages", "mail": "Mail",
        "calendar": "Calendar", "music": "Music", "spotify": "Spotify", "photos": "Photos",
        "maps": "Maps", "slack": "Slack", "chatgpt": "ChatGPT", "chat gpt": "ChatGPT",
        "codex": "Codex", "reminders": "Reminders", "calculator": "Calculator", "preview": "Preview",
        "visual studio code": "Visual Studio Code", "vs code": "Visual Studio Code",
        "discord": "Discord", "figma": "Figma", "notion": "Notion"
    ]
    static let browserIDs = [
        "Safari": "com.apple.Safari", "Google Chrome": "com.google.Chrome", "Firefox": "org.mozilla.firefox",
        "Arc": "company.thebrowser.Browser", "Brave Browser": "com.brave.Browser", "Microsoft Edge": "com.microsoft.edgemac"
    ]
    static let browsers = Set(browserIDs.values)
    static let browserKeys = ["cmd+t", "cmd+bracketleft", "cmd+bracketright"]
    static let sites = [
        "youtube": "https://www.youtube.com/", "you tube": "https://www.youtube.com/",
        "google": "https://www.google.com/", "gmail": "https://mail.google.com/",
        "github": "https://github.com/", "git hub": "https://github.com/",
        "wikipedia": "https://www.wikipedia.org/", "reddit": "https://www.reddit.com/",
        "youtube music": "https://music.youtube.com/", "google maps": "https://maps.google.com/",
        "google drive": "https://drive.google.com/", "netflix": "https://www.netflix.com/",
        "canva.com": "https://www.canva.com/", "canva": "https://www.canva.com/",
        "google docs": "https://docs.google.com/", "google sheets": "https://sheets.google.com/"
    ]

    var description: String {
        switch self {
        case .app(let name): return "open " + name
        case .site(let url): return "visit " + url
        case .tab: return "new tab"
        case .back: return "go back"
        case .forward: return "go forward"
        case .scroll(let direction): return "scroll " + direction.rawValue
        }
    }

    var name: String {
        switch self {
        case .app: return "open_app"
        case .site: return "open_site"
        case .scroll: return "scroll"
        default: return "key"
        }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: ",", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".! ").union(.whitespacesAndNewlines))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func command(_ clause: String) -> Self? {
        switch clause {
        case "new tab", "open a new tab", "open new tab": return .tab
        case "go back", "navigate back": return .back
        case "go forward", "navigate forward": return .forward
        case "scroll down": return .scroll(.down)
        case "scroll up": return .scroll(.up)
        default: break
        }
        for verb in ["open up ", "open ", "launch ", "switch to ", "go to ", "visit "] where clause.hasPrefix(verb) {
            let target = String(clause.dropFirst(verb.count))
            if verb != "visit ", let app = apps[target] { return .app(app) }
            if verb != "switch to ", verb != "launch ", let url = sites[target] { return .site(url) }
        }
        return nil
    }

    struct Route: Equatable {
        var actions: [VoiceNavigation] = []
        var complete = false
    }

    /// Recognition replaces the entire phrase. A new clause confirms the
    /// preceding one, but never inherits its stability time after a rewrite.
    struct Stability {
        private(set) var actions: [VoiceNavigation] = []
        private var since: [Double] = []

        mutating func update(_ route: Route, at now: Double, live: Bool) -> [Double] {
            let shared = live ? zip(actions, route.actions).prefix(while: ==).count
                              : (actions == route.actions ? actions.count : 0)
            actions = route.actions
            since = Array(since.prefix(shared)) + Array(repeating: now, count: actions.count - shared)
            return since.enumerated().map { index, start in
                let confirmed = !route.complete || (live && index + 1 < actions.count)
                return start + (confirmed ? (live ? 42 : 65) : 180)
            }
        }
    }

    /// Outside incremental speech, only handle a whole, explicitly named
    /// destination. Relative actions and corrections need the task context.
    static func directLaunch(_ text: String) -> Route? {
        guard text.utf8.count <= 160, !text.contains(where: \.isNewline) else { return nil }
        let route = parse(text, allowCorrection: false)
        guard route.complete, let first = route.actions.first else { return nil }
        switch first {
        case .app(let name):
            if route.actions.count == 1 { return route }
            guard route.actions.count == 2, browserIDs[name] != nil, case .site = route.actions[1] else { return nil }
            return route
        case .site: return route.actions.count == 1 ? route : nil
        default: return nil
        }
    }

    static func parse(_ text: String, allowCorrection: Bool = true) -> Route {
        var words = normalize(text)
        if words.hasPrefix("please ") { words.removeFirst(7) }
        // Only a correction of a recognized launch can supply an abbreviated replacement.
        for marker in [" no actually ", " actually ", " no "] where allowCorrection {
            let pair = words.components(separatedBy: marker)
            if pair.count == 2, case .app = command(pair[0]) {
                words = apps[pair[1]] == nil ? pair[1] : "open " + pair[1]
                break
            }
        }
        if words.hasSuffix(" and") || words.hasSuffix(" then") { words += " …" }
        let clauses = words.replacingOccurrences(of: " and then ", with: " and ")
            .replacingOccurrences(of: " then ", with: " and ").components(separatedBy: " and ")
        var route = Route()
        for clause in clauses {
            guard route.actions.count < 4, let action = command(clause) else { return route }
            route.actions.append(action)
        }
        route.complete = !route.actions.isEmpty
        return route
    }
}

/// One spoken turn. Only the main actor writes the receipts. Record dispatch
/// synchronously, before waiting for an app to come forward or a final to arrive.
@MainActor final class VoiceFlight {
    typealias Action = VoiceNavigation
    let ticket: Int
    let gate: LiveGate
    let frames: LiveFrameSource
    let desktop: LiveDesktop
    let sink: InputSink
    private var worker: Task<Void, Never>?
    private var planning: Task<Void, Never>?
    private var planned = "", requests = 0
    private var hint: (prefix: String, text: String, frame: Int, pid: Int32?, signature: [UInt8], geometry: LiveGeometry)?
    private var steer: LiveSteering?
    private var previewFrame: Int?
    private var previewPID: Int32?
    private var liveMode = false
    var previewCount: Int { requests }
    private var stability = Action.Stability()
    private var receipts: [(index: Int, action: Action, time: Double)] = []
    private var onPost: ((Action, Double, Bool) -> Void)?
    var lastPost: Double? { receipts.last?.time }
    private(set) var failed = false
    private var revision = 0
    private var browser: String?
    var sent: [Action] { receipts.map(\.action) }

    init(ticket: Int, gate: LiveGate, frames: LiveFrameSource, desktop: LiveDesktop, sink: InputSink) {
        (self.ticket, self.gate, self.frames, self.desktop, self.sink) = (ticket, gate, frames, desktop, sink)
    }

    func cancel() {
        worker?.cancel()
        planning?.cancel()
        worker = nil
        planning = nil
        steer = nil
    }

    func update(_ text: String, revision: Int, live: Bool, socket: (any LiveTransport)?,
                plan: @escaping @Sendable (String, LiveFrame, LiveSteering?) async -> String?) {
        liveMode = live
        guard gate.currentSpeech(ticket, revision) else { return }
        // A newer snapshot may have superseded one before it reached this actor.
        // The missing words cannot count as evidence that a clause was stable.
        if revision != self.revision + 1 { stability = Action.Stability() }
        self.revision = revision
        let words = Action.normalize(text)
        let route = Action.parse(words)
        let corrected = !planned.isEmpty && !words.hasPrefix(planned + " ") && words != planned
        if corrected {
            if !live || steer == nil || stability.actions != route.actions {
                planning?.cancel()
                steer = nil
            }
            planned = ""
            hint = nil
        }
        let readyAt = stability.update(route, at: nowMs(), live: live)
        worker?.cancel()
        worker = Task { [weak self] in
            guard let self else { return }
            await navigate(route, run: ticket, version: revision, readyAt: readyAt)
            guard !route.complete, !failed, valid(ticket, revision), requests < 2 else { return }
            let count = words.split(separator: " ").count
            guard count >= 5, count >= planned.split(separator: " ").count + 4, words.count <= 600 else { return }
            // Coalesce bursts. Never queue a cloud request for each word.
            try? await Task.sleep(for: .milliseconds(live ? 95 : 155))
            // A launch can redraw the whole display. Coalesce its animation and pick the latest frame.
            if live, lastPost != nil {
                let until = nowMs() + 180
                while valid(ticket, revision), let screen = frames as? LiveScreen,
                      nowMs() < until, nowMs() - screen.scene.current.changed < 45 {
                    try? await Task.sleep(for: .milliseconds(12))
                }
            }
            guard valid(ticket, revision), let frame = safeFrame() else { return }
            requests += 1
            planned = words
            let done = sent.map(\.description).joined(separator: ", ")
            let input = "Unfinished speech: " + words + "\nNavigation already sent: " + done
            let pid = desktop.frontApp()?.pid
            if live, let steer, previewFrame == frame.id, pid == previewPID,
               steer.steer("Use this updated partial instead. Still observation only.\n" + input) {
                return
            }
            planning?.cancel()
            let session = socket?.steering()
            (steer, previewFrame, previewPID) = (session, frame.id, pid)
            planning = Task { [weak self] in
                let result = await plan(input, frame, session)
                guard let self, !Task.isCancelled, self.steer === session else { return }
                self.steer = nil
                guard let result, !planned.isEmpty, gate.currentSpeech(ticket, self.revision) else { return }
                hint = (planned, result, frame.id, pid, frame.signature, frame.geometry)
            }
        }
    }

    func suggestion(for final: String, frame: LiveFrame) -> String? {
        guard let hint, hint.pid == desktop.frontApp()?.pid, hint.geometry == frame.geometry,
              hint.frame == frame.id || (liveMode && !SceneClock.differs(hint.signature, frame.signature)) else { return nil }
        let text = Action.normalize(final)
        return text == hint.prefix || text.hasPrefix(hint.prefix + " ") ? hint.text : nil
    }

    private func valid(_ run: Int, _ version: Int?) -> Bool {
        !Task.isCancelled && (version.map { gate.currentSpeech(run, $0) } ?? (gate.isCurrent(run) && !gate.isSpeaking))
    }

    private func safeFrame() -> LiveFrame? {
        guard nowMs() - frames.checkedAt < 650, let frame = frames.latest,
              (try? desktop.checkSurface(frame, sink: sink)) != nil,
              let front = desktop.frontApp(), front.pid != getpid(), !desktop.ownsKeyboard,
              !LiveHardLines.isBlocked(bundleID: front.bundleID), !desktop.secureInput,
              desktop.focus().isPassword != true else { return nil }
        do { try (sink as? PreparedInputSink)?.checkListening(); return frame } catch { return nil }
    }

    /// The task opens at the final transcript. Attach earlier receipts to
    /// that task, then report each new dispatch before waiting for activation.
    func observePosts(_ receive: @escaping (_ action: Action, _ time: Double, _ first: Bool) -> Void) {
        for (index, receipt) in receipts.enumerated() { receive(receipt.action, receipt.time, index == 0) }
        onPost = receive
    }

    private func record(_ action: Action, at index: Int, time: Double) {
        receipts.append((index, action, time))
        if case .app(let name) = action { browser = Action.browserIDs[name] }
        hint = nil
        steer = nil
        planning?.cancel()
        onPost?(action, time, receipts.count == 1)
    }

    func navigate(_ route: Action.Route, run: Int, version: Int?, readyAt: [Double] = []) async {
        for (index, action) in route.actions.enumerated() {
            guard valid(run, version), !failed else { return }
            if let prior = receipts.last(where: { $0.index == index }) {
                if prior.action == action { continue }
                // A corrected app can replace the old one. Never replay a relative action on a revision.
                guard case .app = action, case .app = prior.action, index == 0 else { return }
            }
            if version != nil {
                guard readyAt.indices.contains(index) else { return }
                let remaining = readyAt[index] - nowMs()
                if remaining > 0 { try? await Task.sleep(for: .milliseconds(remaining)) }
                guard valid(run, version) else { return }
            }
            guard receipts.count < 6, var frame = safeFrame() else { return }
            if index > 0, let browser, desktop.frontApp()?.bundleID != browser {
                // A recognition update can arrive while the requested browser is still launching.
                for _ in 0..<75 where desktop.frontApp()?.bundleID != browser {
                    guard valid(run, version) else { return }
                    try? await Task.sleep(for: .milliseconds(12))
                }
                guard valid(run, version), desktop.frontApp()?.bundleID == browser, let current = safeFrame() else { return }
                frame = current
            }
            let step: Step
            switch action {
            case .site(let address):
                guard desktop.applicationPID == nil, let url = URL(string: address) else { return }
                do {
                    try await desktop.openSite(url, browser: browser) { launch in
                        guard valid(run, version), safeFrame() != nil,
                              browser == nil || desktop.frontApp()?.bundleID == browser else { throw Rejection.superseded }
                        try gate.start(run: run, sink: sink, revision: version, launch)
                        record(action, at: index, time: nowMs())
                    }
                } catch { if valid(run, version) { failed = true } }
                continue
            case .app(let name): step = Step(name: action.name, command: .openApp(name))
            case .scroll(let direction):
                let size = frame.geometry.pixels
                let center = CGPoint(x: frame.geometry.display.midX, y: frame.geometry.display.midY)
                guard let front = desktop.frontApp(), WindowList.top(at: center, in: desktop.windows())?.pid == front.pid
                else { return }
                step = Step(name: action.name, command: .scroll(x: size.width / 2, y: size.height / 2, direction, amount: 6))
            case .tab, .back, .forward:
                guard let id = desktop.frontApp()?.bundleID, Action.browsers.contains(id) else { return }
                let key = action == .tab ? "cmd+t" : action == .back ? "cmd+[" : "cmd+]"
                step = Step(name: action.name, command: .key(KeyChord(key)!))
            }
            let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
            executor.speechRevision = version
            executor.didPost = { [weak self] time in self?.record(action, at: index, time: time) }
            executor.checkUser = { [weak self] in
                guard let self, valid(run, version), safeFrame() != nil else { throw Rejection.superseded }
            }
            let context = StepContext(run: run, turn: 1, frame: frame, windows: desktop.windows(),
                                      front: desktop.frontApp()?.pid, focus: desktop.focusedElement())
            let outcome = await executor.perform(step, context)
            if !outcome.ran, valid(run, version) { failed = true; return }
        }
    }

    func covers(_ route: Action.Route) -> Bool {
        route.complete && !failed && route.actions.enumerated().allSatisfy { index, action in
            receipts.last(where: { $0.index == index })?.action == action
        }
    }
}
