import AppKit
import Carbon
import SkySteerCore

/// The one place live-brain input is posted. The ticket check and the post share one lock with revocation,
/// so a stop, takeover or new instruction voids every older post. Nothing slow runs inside the lock.
public final class LiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var revision = 0

    /// Revoke the previous hypothesis synchronously, before work reaches the main actor.
    public func reviseSpeech(_ ticket: Int) -> Int? {
        lock.withLock {
            guard !closed, epoch == ticket, speaking else { return nil }
            endPress()
            revision += 1
            return revision
        }
    }

    func currentSpeech(_ ticket: Int, _ version: Int) -> Bool {
        lock.withLock { permits(ticket, version) }
    }

    private func permits(_ ticket: Int, _ version: Int?) -> Bool {
        !closed && epoch == ticket && (version.map { speaking && revision == $0 } ?? !speaking)
    }
    private var lastStop = 0
    private var lastDiscard = 0
    private var speaking = false, closed = false
    /// The newest words that were taken to be acted on, from the moment they are taken, so before the main thread hears
    /// of them, until their task ends. Nil when there is nothing a takeover could interrupt.
    private var accepted: Int?
    private var releaseDrag: (@Sendable () throws -> Void)?
    private var dragDestination: PointerDestination?
    private var leaveApplication: (@Sendable () -> Void)?

    public init() {}

    public var ticket: Int { lock.withLock { epoch } }
    public func isCurrent(_ ticket: Int) -> Bool { lock.withLock { epoch == ticket } }
    /// The user started speaking; nothing posts until the words arrive or the task stops.
    public var isSpeaking: Bool { lock.withLock { speaking } }

    /// A task is open or about to be. Without one, the user's clicks interrupt nothing.
    public var isWorking: Bool { lock.withLock { accepted != nil } }

    /// Takes the words of `ticket`. False when anything newer has happened, or the session is over.
    func accept(_ ticket: Int) -> Bool {
        lock.withLock {
            guard epoch == ticket, !closed else { return false }
            accepted = ticket
            return true
        }
    }

    /// Lets an open task go on under `ticket`, which brought no words. `words` are the newest it has taken in, so that a
    /// takeover can still interrupt it. False when anything newer has happened, or the session is over.
    func goOn(_ ticket: Int, with words: Int) -> Bool {
        lock.withLock {
            guard epoch == ticket, !closed else { return false }
            accepted = max(accepted ?? words, words)
            return true
        }
    }

    enum EarlierWords { case discarded, waiting, resume(Int) }

    /// Decide under one lock so a concurrent Stop cannot fall between checking the old
    /// sentence and giving it a new ticket after a hold that ended without words.
    func earlierWords(_ ticket: Int) -> EarlierWords {
        lock.withLock {
            guard !closed, ticket >= max(lastStop, lastDiscard) else { return .discarded }
            guard !speaking, accepted != epoch else { return .waiting }
            let next = step(held: false, stop: false)
            accepted = next
            return .resume(next)
        }
    }

    /// The task of `run` is over. Words taken since then are still on their way and stay interruptible.
    func finish(_ run: Int) {
        lock.withLock {
            if let accepted, accepted <= run {
                self.accepted = nil
                endFocus()
            }
        }
    }

    /// Runs only for a submitted task. The owning app can then handle
    /// buttons at the position of the directed move even after losing key.
    @MainActor func focusApplication(run: Int, sink: any InputSink) throws -> Bool {
        guard let device = sink as? any PreparedInputSink, device.applicationPID != nil,
              lock.withLock({ leaveApplication == nil }), let focus = try device.prepareFocus() else { return false }
        return try lock.withLock {
            guard permits(run, nil), accepted != nil else { throw Rejection.superseded }
            guard leaveApplication == nil else { return false }
            try focus.enter()
            leaveApplication = focus.leave
            return true
        }
    }

    private func endFocus() {
        leaveApplication?()
        leaveApplication = nil
    }

    /// The user takes over, with Esc or by using the Mac. Esc also drops what is still being said or transcribed; any
    /// other input counts only against work, since the user may well click around while dictating. Nil when it
    /// interrupts nothing.
    public func takeOver(escape: Bool) -> Int? {
        lock.withLock { accepted != nil || (escape && speaking) ? step(held: false, stop: true) : nil }
    }

    /// Stops because the words of `ticket` were lost, unless a stop or newer input has already replaced them.
    public func stop(losing ticket: Int) -> Int? {
        lock.withLock { ticket < max(lastStop, lastDiscard) ? nil : step(held: false, stop: true) }
    }

    /// The sound that held `ticket` had no words. Lets go of the hold, unless anything newer has happened since. Not a
    /// stop: what ran before the sound goes on from a new picture. Nil when something newer decides instead.
    public func release(holding ticket: Int) -> Int? {
        lock.withLock { epoch == ticket && speaking && !closed ? step(held: false, stop: false) : nil }
    }

    /// The sound of `ticket` was let go of and has words after all. Voids older posts and holds like new speech. Nil when
    /// a stop or typed words have replaced it since.
    public func hold(again ticket: Int) -> Int? {
        lock.withLock { closed || ticket < max(lastStop, lastDiscard) ? nil : step(held: true, stop: false) }
    }

    /// Nothing is sent through this gate ever again. The session has lost the screen or is over.
    public func close() {
        lock.withLock {
            _ = step(held: false, stop: true)
            closed = true
        }
    }

    /// The mouse button is down on our account.
    var isHolding: Bool { lock.withLock { releaseDrag != nil } }

    /// Voids every older post. Safe from any thread, including the input monitor's.
    /// `stop` also voids words that were spoken before it but are transcribed later.
    @discardableResult
    public func advance(held: Bool = false, stop: Bool = false) -> Int {
        lock.withLock { step(held: held, stop: stop) }
    }

    /// Advances only when nothing newer has happened since `ticket`; nil otherwise. One step under the lock,
    /// so a stop from another thread can never be overtaken by late speech. `accept` takes the words of `ticket`.
    public func advance(from ticket: Int, held: Bool = false, stop: Bool = false, accept: Bool = false) -> Int? {
        lock.withLock {
            guard epoch == ticket, !(accept && closed) else { return nil }
            let next = step(held: held, stop: stop)
            if accept { accepted = next }
            return next
        }
    }

    /// The user or the monitor stopped everything after `ticket` was taken.
    public func wasStopped(since ticket: Int) -> Bool { lock.withLock { closed || ticket < lastStop } }

    /// Typed words or Continue replace speech: everything said before is void, without counting as a stop. One step, so
    /// a late transcript or a lost one is either before it or has no effect. Nil once the session is over.
    func replaceSpeech(held: Bool) -> Int? {
        lock.withLock {
            guard !closed else { return nil }
            let next = step(held: held, stop: false)
            (lastDiscard, accepted) = (next, next)
            return next
        }
    }

    /// Words from `ticket` were stopped or replaced, so their late transcript means nothing.
    public func isDiscarded(_ ticket: Int) -> Bool { lock.withLock { closed || ticket < max(lastStop, lastDiscard) } }

    private func step(held: Bool, stop: Bool) -> Int {
        endPress()
        endDrag()
        if stop { endFocus() }
        epoch += 1
        if stop { (lastStop, accepted) = (epoch, nil) }
        speaking = held
        return epoch
    }

    public func release(run: Int) {
        lock.withLock { if run == epoch { endDrag() } }
    }

    private func endDrag() {
        let release = releaseDrag
        releaseDrag = nil
        dragDestination = nil
        try? release?()
    }

    /// Starts something that is not an input event, such as opening an app, under the same checks as a post.
    func start(run: Int, sink: any InputSink, revision: Int? = nil, _ body: () throws -> Void) throws {
        try lock.withLock {
            guard permits(run, revision) else { throw Rejection.superseded }
            try (sink as? any PreparedInputSink)?.checkListening()
            try body()
        }
    }

    private var pendingRelease: PendingRelease?

    private func endPress() {
        let release = pendingRelease
        pendingRelease = nil
        release?.send()
    }

    func releasePress(_ press: PendingRelease) {
        lock.withLock {
            if pendingRelease === press { endPress() }
        }
    }

    func beginPress(_ action: InputAction, run: Int, sink: any InputSink, revision: Int?,
                    destination: PointerDestination?) throws -> PendingRelease? {
        guard let device = sink as? any PreparedInputSink,
              let press = try device.preparePress(action, destination: destination) else { return nil }
        try validateEarlyInput(action, revision: revision)
        return try lock.withLock {
            guard permits(run, revision) else { throw Rejection.superseded }
            guard pendingRelease == nil, releaseDrag == nil else { throw Rejection.inputFailed }
            let release = try press()
            pendingRelease = release
            return release
        }
    }

    private func validateEarlyInput(_ action: InputAction, revision: Int?) throws {
        if revision != nil {
            switch action {
            case .scroll: break
            case .key(let chord) where VoiceNavigation.browserKeys.contains(chord.description): break
            default: throw Rejection.invalid
            }
        }
    }

    public func post(_ action: InputAction, run: Int, sink: any InputSink) throws {
        try post(action, run: run, sink: sink, revision: nil)
    }

    func post(_ action: InputAction, run: Int, sink: any InputSink, revision: Int?,
              destination: PointerDestination? = nil) throws {
        try validateEarlyInput(action, revision: revision)
        // Drag tracking belongs to the window that received mouse-down, including
        // when the pointer crosses a window boundary or cancellation drains mouse-up.
        let recipient: PointerDestination?
        switch action {
        case .dragMove, .dragUp:
            recipient = try lock.withLock {
                guard permits(run, revision), releaseDrag != nil else { throw Rejection.superseded }
                return dragDestination
            }
        default: recipient = destination
        }
        func prepared(_ input: InputAction) throws -> @Sendable () throws -> Void {
            if let device = sink as? any PreparedInputSink { return try device.prepare(input, destination: recipient) }
            return { try sink.perform(input) }
        }
        let send = try prepared(action)
        var release: (@Sendable () throws -> Void)?
        switch action {
        case .dragDown(let point), .dragMove(let point): release = try prepared(.dragUp(point))
        default: break
        }
        try lock.withLock {
            guard permits(run, revision) else { throw Rejection.superseded }
            guard pendingRelease == nil else { throw Rejection.inputFailed }
            switch action {
            case .dragMove, .dragUp: guard releaseDrag != nil else { throw Rejection.superseded }
            default: guard releaseDrag == nil else { throw Rejection.inputFailed }
            }
            try send()
            dragDestination = release == nil ? nil : recipient
            releaseDrag = release
        }
    }
}

/// Everything the executor reads from the Mac. Unit tests replace it.
@MainActor public protocol LiveDesktop: AnyObject {
    /// Session-pinned app. Its own window order and focus are used even when
    /// the user is typing in a different foreground process.
    var applicationPID: Int32? { get }
    /// A directed key can still go to a different window of the same app.
    /// When known, its focused window must be on the captured display.
    var focusedWindowFrame: CGRect? { get }
    func target(at point: CGPoint) -> LiveTarget
    func locations(of label: String, in frame: LiveFrame) async -> [CGPoint]
    func focus() -> LiveTarget
    /// Only the identity of the focused element, cheap enough to ask between pieces of typed text.
    func focusedElement() -> ElementRef?
    /// The focused field of this app could not be read: asks it to show its accessibility tree in the way VoiceOver does.
    /// True when it was asked just now, so its tree may be a moment away.
    func wakeAccessibility(pid: Int32) -> Bool
    func display() -> CGRect
    func frontApp() -> (pid: Int32, bundleID: String?)?
    func bundleID(pid: Int32) -> String?
    func windows() -> [WindowStamp]
    /// AppKit's actual mouse recipient. Zero means no hit, nil means the
    /// desktop has no separate hit tester and uses the visible front window.
    func pointerWindow(at point: CGPoint) -> Int?
    var secureInput: Bool { get }
    /// One of Glance's own windows has the keyboard, also while another app stays active.
    var ownsKeyboard: Bool { get }
    /// Text of this very field, to check what was typed. Nil when it cannot be read, is long, or is a password.
    func text(of field: ElementRef) -> String?
    /// Names of the running apps, the one in front first.
    func apps() -> [String]
    /// Throws a refusal when the app is missing, blocked or did not come to the front. `commit` runs the
    /// launch itself only while the command is still valid.
    func openSite(_ url: URL, browser: String?, commit: (() -> Void) throws -> Void) async throws
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws
    /// The status capsule, which steps aside for the model's own pointer commands. Nil when there is none.
    var capsule: LiveCapsule? { get }
}

public extension LiveDesktop {
    var applicationPID: Int32? { nil }
    var focusedWindowFrame: CGRect? { nil }

    internal func checkApplicationKeyboard() throws {
        guard applicationPID != nil, let window = focusedWindowFrame else { return }
        guard display().contains(window) else { throw Rejection.focusChanged }
    }

    /// A session can only look and act on the same surface. Recheck before
    /// sending images (including partial speech) and again at dispatch.
    internal func checkSurface(_ frame: LiveFrame, sink: any InputSink) throws {
        guard frame.geometry.applicationPID == applicationPID,
              (sink as? any PreparedInputSink)?.applicationPID == applicationPID else { throw Rejection.windowChanged }
        guard let pid = applicationPID else { return }
        guard pid > 0, pid != getpid(), let app = frontApp(), app.pid == pid,
              display() == frame.geometry.display,
              windows().contains(where: { $0.pid == pid && !$0.isOwn && $0.layer == 0 &&
                  $0.bounds.intersects(frame.geometry.display) }) else { throw Rejection.windowChanged }
        if LiveHardLines.isBlocked(bundleID: app.bundleID) { throw Rejection.blockedApp }
        if secureInput { throw Rejection.secureField }
    }
    func pointerWindow(at point: CGPoint) -> Int? { nil }
    func locations(of label: String, in frame: LiveFrame) async -> [CGPoint] { [] }
    /// A desktop without accessibility trees to wake, such as a test's, has nothing to do here.
    func wakeAccessibility(pid: Int32) -> Bool { false }
    var capsule: LiveCapsule? { nil }
    func openSite(_ url: URL, browser: String?, commit: (() -> Void) throws -> Void) async throws { throw Rejection.unknownTarget }
}

/// Glance's status capsule. Pictures leave it out, so the model plans clicks on whatever lies below it; when
/// one of them lands under it, the capsule moves out of the way instead of the click being refused.
@MainActor public protocol LiveCapsule: AnyObject {
    /// Its window number while it is on screen and may move.
    var windowID: Int? { get }
    /// Moves to the other end of the screen: from the top to the bottom, or back.
    func moveAside()
    /// Presentation only, after the input gate has committed the action.
    func pointerPosted(_ action: InputAction)
    /// Pair with the matching terminal answer before displaying anything.
    func prepareGuidance(_ marks: [ScreenMark], run: Int, frame: LiveFrame, frames: LiveFrameSource)
}

public extension LiveCapsule {
    func pointerPosted(_ action: InputAction) {}
    func prepareGuidance(_ marks: [ScreenMark], run: Int, frame: LiveFrame, frames: LiveFrameSource) {}
}

public enum Outcome: Equatable, Sendable {
    case executed(startedAt: Double, finishedAt: Double, changed: Double?)
    case refused(code: String, message: String, reason: Rejection, changed: Double?)

    var forModel: String {
        switch self {
        case .executed: return "sent"
        case .refused(_, let message, _, _): return "not done: \(message)"
        }
    }
    var ran: Bool { if case .executed = self { return true } else { return false } }
    var changed: Double? {
        switch self {
        case .executed(_, _, let changed), .refused(_, _, _, let changed): return changed
        }
    }
}

struct Refusal: Error {
    let code: String
    let message: String
    let reason: Rejection
    var changed: Double?
}

extension LiveCommand {
    var isPointer: Bool {
        switch self {
        case .click, .drag, .move, .hold, .release: return true
        default: return false
        }
    }
    var sendsInput: Bool {
        switch self {
        case .click, .drag, .scroll, .type, .key, .openApp, .move, .hold, .release: return true
        default: return false
        }
    }
    var isScroll: Bool { if case .scroll = self { return true } else { return false } }
    var usesKeyboard: Bool {
        switch self {
        case .type, .key: return true
        default: return false
        }
    }
}

/// What the executor needs from the brain for one command.
struct StepContext {
    let run: Int
    let turn: Int
    let frame: LiveFrame
    /// Windows at every layer when the turn started; the quick guard compares against these.
    let windows: [WindowStamp]
    /// The app in front and what had the keyboard when the model looked.
    var front: Int32?, focus: ElementRef?
    var expectedClick: ConditionalClick?
    var requiredField: ElementRef?
    var typedReview: TypedReview?
    var alignMenuPointer = false
    var followingMenu = false
    var retryingMenu = false
}

/// Natural typing rhythm: keys stay down for a human dwell in the input sink;
/// this decides the pause between them using bigram timing, hand alternation,
/// short bursts, thinking pauses and, in long passages, corrected typos.
struct HumanTypist {
    private var state: UInt64
    private var burstLeft = 0

    private static let fastBigrams: Set<String> = [
        "th", "he", "in", "er", "an", "re", "on", "at", "en", "nd", "ti", "es", "or", "te",
        "of", "ed", "is", "it", "al", "ar", "st", "to", "nt", "ng", "se", "ha", "as", "ou",
        "io", "le", "ve", "co", "me", "de", "hi", "ri", "ro", "ic", "ne", "ea", "ra", "ce",
        "li", "ch", "ll", "be", "ma", "si", "om", "ur",
    ]
    private static let slowBigrams: Set<String> = [
        "br", "gr", "pl", "qu", "un", "up", "my", "by", "gy", "vy", "za", "ze", "zo", "qa",
    ]
    private static let hands: [Character: Int] = {
        var map: [Character: Int] = [:]
        for character in "qwertasdfgzxcvb12345" { map[character] = 0 }
        for character in "yuiophjklnm67890" { map[character] = 1 }
        return map
    }()
    private static let keyboardRows = ["1234567890", "qwertyuiop", "asdfghjkl", "zxcvbnm"]
    private static let typoNeighbors: [Character: [Character]] = {
        var map: [Character: [Character]] = [:]
        for (rowIndex, row) in keyboardRows.enumerated() {
            let keys = Array(row)
            for (index, key) in keys.enumerated() {
                var neighbors: [Character] = []
                if index > 0 { neighbors.append(keys[index - 1]) }
                if index + 1 < keys.count { neighbors.append(keys[index + 1]) }
                if rowIndex > 0 {
                    let above = Array(keyboardRows[rowIndex - 1])
                    let ratio = Double(index) / Double(max(1, keys.count - 1)) * Double(max(0, above.count - 1))
                    neighbors.append(above[min(above.count - 1, max(0, Int(ratio.rounded())))])
                }
                if rowIndex + 1 < keyboardRows.count {
                    let below = Array(keyboardRows[rowIndex + 1])
                    let ratio = Double(index) / Double(max(1, keys.count - 1)) * Double(max(0, below.count - 1))
                    neighbors.append(below[min(below.count - 1, max(0, Int(ratio.rounded())))])
                }
                map[key] = Array(Set(neighbors)).sorted { String($0) < String($1) }
            }
        }
        return map
    }()
    init(seed: UInt64 = UInt64.random(in: 1...UInt64.max)) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    private mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / 9_007_199_254_740_992.0
    }

    private mutating func next(_ range: ClosedRange<Double>) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * unit()
    }

    private mutating func nextInt(_ range: ClosedRange<Int>) -> Int {
        let value = Double(range.lowerBound) + Double(range.upperBound - range.lowerBound) * unit()
        return min(range.upperBound, max(range.lowerBound, Int(value.rounded())))
    }

    // Five characters per word. Normalize this passage's pauses together with
    // the mean key dwell, retaining longer breaks at punctuation and between words.
    mutating func schedule(_ pieces: [String], wpm: Int) -> (scale: Double, gaps: [Double]) {
        var gaps: [Double] = []
        for index in 0..<max(0, pieces.count - 1) {
            gaps.append(flight(after: pieces[index], following: pieces[index + 1]))
        }
        let count = Double(max(1, pieces.count))
        let duration = 12 * count / Double(CompatibilitySettings.boundedWPM(wpm))
        let scale = duration / (count * 0.080 + gaps.reduce(0, +))
        return (scale, gaps.map { $0 * scale })
    }

    mutating func initialPause(characterCount: Int = 0) -> Double {
        let base = next(0.22...0.55)
        let comprehension = min(2.4, Double(max(0, characterCount)) * next(0.004...0.009))
        return base + comprehension
    }

    mutating func flight(after piece: String) -> Double {
        flight(after: piece, following: nil)
    }

    mutating func flight(after piece: String, following: String?) -> Double {
        var delay = baseGap(after: piece, following: following)
        if "!?".contains(piece) || piece == "." {
            if unit() < 0.35 { delay += next(0.18...0.55) }
            burstLeft = 0
            return delay
        }
        if burstLeft <= 0 {
            burstLeft = nextInt(3...8)
            delay += next(0.08...0.24)
        } else {
            burstLeft -= 1
            delay *= next(0.90...1.02)
        }
        if piece == " " && unit() < 0.20 { delay += next(0.06...0.18) }
        return delay
    }

    private mutating func baseGap(after piece: String, following: String?) -> Double {
        if piece == "\n" { return next(0.22...0.45) }
        if piece == "\t" { return next(0.10...0.22) }
        if ".!?".contains(piece) { return next(0.36...0.62) }
        if ",;:".contains(piece) { return next(0.16...0.32) }
        if piece == " " { return next(0.042...0.105) }
        if piece.count == 1, let following, following.count == 1 {
            let pair = piece.lowercased() + following.lowercased()
            if Self.fastBigrams.contains(pair) { return next(0.018...0.050) }
            if Self.slowBigrams.contains(pair) || pair.first == pair.last { return next(0.052...0.118) }
            let first = Character(piece.lowercased()), second = Character(following.lowercased())
            if let a = Self.hands[first], let b = Self.hands[second], a == b {
                return next(0.036...0.090)
            }
            if let a = Self.hands[first], let b = Self.hands[second], a != b {
                return next(0.022...0.065)
            }
        }
        return next(0.026...0.082)
    }

    private static func hasTypoNeighbor(for piece: String) -> Bool {
        guard piece.count == 1, let character = piece.first, character.isASCII else { return false }
        return typoNeighbors[Character(character.lowercased())]?.isEmpty == false
    }

    private mutating func typoCharacter(for piece: String) -> Character? {
        guard Self.hasTypoNeighbor(for: piece), let character = piece.first else { return nil }
        let lower = Character(character.lowercased())
        guard let neighbors = Self.typoNeighbors[lower], !neighbors.isEmpty else { return nil }
        let wrong = neighbors[min(neighbors.count - 1, Int(unit() * Double(neighbors.count)))]
        return character.isUppercase ? Character(wrong.uppercased()) : wrong
    }

    private mutating func dwellWeight(for piece: String, following: String?) -> Double {
        if piece == "\n" || piece == "\t" { return next(0.95...1.10) }
        if piece.count == 1, let character = piece.first {
            if character.isUppercase || "!@#$%^&*()_+{}|:\"<>?~".contains(character) {
                return next(1.02...1.16)
            }
            if ".!?,;:".contains(character) { return next(0.98...1.10) }
            if let following, following.count == 1,
               let a = Self.hands[Character(piece.lowercased())],
               let b = Self.hands[Character(following.lowercased())], a == b {
                return next(0.96...1.10)
            }
        }
        return next(0.90...1.06)
    }

    /// Long passages include occasional adjacent-key typos followed by Backspace and the
    /// correct key. Time is normalized over the final passage length so the observed
    /// words per minute still matches the requested target.
    mutating func plan(_ pieces: [String], wpm: Int) -> HumanTypingPlan {
        guard !pieces.isEmpty else { return HumanTypingPlan(scale: 1, steps: []) }
        var typoIndices: [Int] = []
        if pieces.count >= 24 {
            var lastTypo = -100
            for index in pieces.indices where index - lastTypo >= 9 && Self.hasTypoNeighbor(for: pieces[index]) {
                if unit() < 0.016 {
                    typoIndices.append(index)
                    lastTypo = index
                }
            }
            if typoIndices.isEmpty, pieces.count >= 48 {
                let middle = pieces.count / 2
                if let index = (middle..<pieces.count).first(where: { Self.hasTypoNeighbor(for: pieces[$0]) })
                    ?? (0..<middle).reversed().first(where: { Self.hasTypoNeighbor(for: pieces[$0]) }) {
                    typoIndices.append(index)
                }
            }
        }
        let typos = Set(typoIndices)
        struct Draft {
            let kind: HumanTypingPlan.Step.Kind
            let counts: Bool
            var gap: Double
            let dwell: Double
        }
        var drafts: [Draft] = []
        for (index, piece) in pieces.enumerated() {
            let nextPiece = index < pieces.count - 1 ? pieces[index + 1] : nil
            if typos.contains(index), let wrong = typoCharacter(for: piece) {
                drafts.append(Draft(kind: .text(String(wrong)), counts: false,
                                    gap: next(0.075...0.165), dwell: next(0.92...1.08)))
                drafts.append(Draft(kind: .delete, counts: false,
                                    gap: next(0.035...0.085), dwell: next(0.90...1.05)))
            }
            let gap = index < pieces.count - 1 ? flight(after: piece, following: nextPiece) : 0
            drafts.append(Draft(kind: .text(piece), counts: true, gap: gap,
                                dwell: dwellWeight(for: piece, following: nextPiece)))
        }
        let pieceCount = Double(max(1, pieces.count))
        let duration = 12 * pieceCount / Double(CompatibilitySettings.boundedWPM(wpm))
        let rawGaps = drafts.dropLast().map(\.gap)
        let dwellSum = drafts.reduce(0) { $0 + $1.dwell }
        let denominator = dwellSum * 0.080 + rawGaps.reduce(0, +)
        let scale = denominator > 0 ? duration / denominator : 1
        let steps = drafts.enumerated().map { index, draft in
            HumanTypingPlan.Step(kind: draft.kind, countsAsTyped: draft.counts,
                                 gap: index < drafts.count - 1 ? draft.gap * scale : 0,
                                 dwellScale: draft.dwell * scale)
        }
        return HumanTypingPlan(scale: scale, steps: steps)
    }
}

/// One keystroke in a humanized typing plan. `gap` is the scaled pause after it.
struct HumanTypingPlan: Sendable {
    struct Step: Sendable, Equatable {
        enum Kind: Sendable, Equatable { case text(String), delete }
        let kind: Kind
        let countsAsTyped: Bool
        let gap: Double
        let dwellScale: Double
    }
    let scale: Double
    let steps: [Step]
}

/// One quadratic Bézier per click. Choose the bend once so successive frames
/// share a smooth path. Reflect outward bends back into the display.
struct PointerGlide {
    let start: CGPoint, end: CGPoint
    private let control: CGPoint
    let durationMs: Double

    init?(from start: CGPoint, to end: CGPoint, display: CGRect,
          speed: Double = CompatibilitySettings.defaultPointerSpeed,
          bend: CGFloat = CGFloat.random(in: 0.10...0.26) * (Bool.random() ? 1 : -1)) {
        let dx = end.x - start.x, dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance.isFinite, distance > 2 else { return nil }
        self.start = start
        self.end = end
        durationMs = min(220, 65 + Double(distance) * 0.12) * 100 / CompatibilitySettings.boundedPointerSpeed(speed)
        let mid = CGPoint(x: start.x + dx / 2, y: start.y + dy / 2)
        let scale = min(160 / distance, max(-160 / distance, bend))
        let candidate = CGPoint(x: mid.x - dy * scale, y: mid.y + dx * scale)
        let opposite = CGPoint(x: mid.x + dy * scale, y: mid.y - dx * scale)
        if display.contains(candidate) { control = candidate }
        else if display.contains(opposite) { control = opposite }
        else { control = mid }
    }

    func point(at progress: CGFloat) -> CGPoint {
        if progress >= 1 { return end }
        let t = progress * progress * (3 - 2 * progress)
        let u = 1 - t
        return CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                       y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
    }
}

@MainActor final class Executor {
    let sink: any InputSink
    let gate: LiveGate
    let desktop: LiveDesktop
    let frames: LiveFrameSource
    private let liveMode: Bool
    private let humanizeInput: Bool
    private let typingWPM: @Sendable () -> Int
    private let pointerSpeed: @Sendable () -> Double
    private let typingDelayScale: Double
    private var humanTypist = HumanTypist()
    /// Throws when the user stopped, took over, or a newer instruction arrived.
    var checkUser: () throws -> Void = {}
    var speechRevision: Int?
    var didPost: (Double) -> Void = { _ in }
    var onTypingField: (ElementRef, StepContext) -> Void = { _, _ in }
    var onGuard: (Double) -> Void = { _ in }
    /// Real input the latest command sent, also when it was refused halfway.
    private(set) var posted: (first: Double, count: Int)?
    /// The newest picture from before the latest command, when that is a left click.
    private(set) var beforeClick: LiveFrame?
    /// Accessibility could not say what is at the target of the latest command, or what has the keyboard. It runs all the same.
    private(set) var unreadable = false
    private(set) var menuTarget = false
    private(set) var systemPointer = false
    private(set) var typingTarget: (pid: Int32?, field: ElementRef?)?
    private let quick = QuickGuard()

    /// What already shows that the latest command worked, without another look at the screen.
    enum Evidence: Equatable {
        case none, confirmed
        /// A click into a text field proves nothing, and needs no proof of its own once text has arrived there.
        case focusing
        /// Text is confirmed when the same field holds it once more than before.
        case typed(String, in: ElementRef, before: Int)
    }
    private(set) var evidence = Evidence.none

    private static func occurrences(of text: String, in field: String) -> Int { field.components(separatedBy: text).count - 1 }

    /// An app takes typed text in a moment after it was posted.
    func confirm(_ evidence: Evidence) async -> Bool {
        guard case .typed(let text, let element, let before) = evidence else { return evidence == .confirmed }
        let deadline = nowMs() + 200
        while true {
            if let field = desktop.text(of: element), Self.occurrences(of: text, in: field) > before { return true }
            guard nowMs() < deadline, (try? await Task.sleep(nanoseconds: 20_000_000)) != nil else { return false }
        }
    }

    init(sink: any InputSink, gate: LiveGate, desktop: LiveDesktop, frames: LiveFrameSource, liveMode: Bool = false,
         humanizeInput: Bool = false, typingWPM: @escaping @Sendable () -> Int = { CompatibilitySettings.defaultWPM },
         pointerSpeed: @escaping @Sendable () -> Double = { CompatibilitySettings.defaultPointerSpeed },
         typingDelayScale: Double = 1) {
        (self.sink, self.gate, self.desktop, self.frames, self.liveMode) = (sink, gate, desktop, frames, liveMode)
        self.humanizeInput = humanizeInput
        self.typingWPM = typingWPM
        self.pointerSpeed = pointerSpeed
        self.typingDelayScale = max(0, typingDelayScale)
    }

    private func humanPause(_ seconds: Double) async throws {
        try user()
        let scaled = max(0, seconds * typingDelayScale)
        if scaled > 0 { try await Task.sleep(nanoseconds: UInt64(scaled * 1_000_000_000)) }
        try user()
    }

    private func humanPause(_ range: ClosedRange<Double>) async throws {
        try await humanPause(range.lowerBound == range.upperBound ? range.lowerBound : Double.random(in: range))
    }

    func perform(_ step: Step, _ context: StepContext) async -> Outcome {
        (posted, beforeClick, evidence, unreadable, menuTarget) = (nil, nil, .none, false, false)
        typingTarget = nil
        systemPointer = false
        do { return try await run(step, context) } catch let refusal as Refusal {
            return .refused(code: refusal.code, message: refusal.message, reason: refusal.reason, changed: refusal.changed)
        } catch let rejection as Rejection {
            return .refused(code: rejection.rawValue, message: rejection.text, reason: rejection, changed: nil)
        } catch {
            return .refused(code: "cancelled", message: "cancelled", reason: .cancelled, changed: nil)
        }
    }

    private func user() throws {
        try Task.checkCancellation()
        try checkUser()
    }

    private func run(_ step: Step, _ context: StepContext) async throws -> Outcome {
        try user()
        try checkScope(context)
        if step.command.usesKeyboard { try await finishOpening(context) }
        if humanizeInput, case .type(let text) = step.command, !text.isEmpty {
            let pause = humanTypist.initialPause(characterCount: text.count)
            try await humanPause(pause * 65 / Double(CompatibilitySettings.boundedWPM(typingWPM())))
            try checkScope(context)
        }
        let frame = context.frame
        var points: [CGPoint] = []
        for (x, y) in step.coordinates {
            guard let point = frame.geometry.point(x, y) else {
                throw Refusal(code: "outside", message: "point is outside the image", reason: .outOfBounds)
            }
            points.append(point)
        }
        if !points.isEmpty, desktop.display() != frame.geometry.display {
            throw Refusal(code: "display_changed", message: "the display changed, use the new image", reason: .displayChanged)
        }
        if step.command.isPointer || step.command.isScroll { try await clearCapsule(from: points) }
        // While the button is held the dragged item moves with the pointer, so what is in front there says nothing.
        let holding = gate.isHolding
        if holding, step.name == "menu" {
            throw Refusal(code: "held", message: "release the mouse before navigating menus", reason: .invalid)
        }
        switch step.command {
        case .move, .wait: break
        case .release: if !holding { throw Refusal(code: "not_held", message: "no mouse button is held", reason: .invalid) }
        default: if holding { throw Refusal(code: "held", message: "the mouse button is held; release it first", reason: .invalid) }
        }
        var changed: Double?
        if step.command.isPointer, !holding { changed = try guardPoint(step, context) }
        if step.command.usesKeyboard, expected(context).afterLaunch {
            try await waitForLaunchFocus(context)
        }
        try await waitForFocus(step, turn: context.turn)
        let inspected = try inspect(step, points, turn: context.turn)
        let target = inspected.targets.first ?? LiveTarget()
        menuTarget = !holding && (target.isMenuControl || context.retryingMenu)
        let fronts = inspected.fronts
        if let click = context.expectedClick {
            guard !desktop.secureInput, !desktop.ownsKeyboard, desktop.frontApp()?.pid == click.target.pid,
                  target.element == click.target,
                  ConditionalClick.matches(target, label: click.label, pid: click.target.pid) else {
                throw Refusal(code: "target_changed", message: "the named control changed", reason: .staleTarget)
            }
            _ = try guardPoint(step, context)
        }
        if let field = context.requiredField {
            guard target.isTextInput, target.element == field, desktop.focusedElement() == field else {
                throw Refusal(code: "focus_changed", message: "the field changed", reason: .focusChanged)
            }
        }
        if let review = context.typedReview, step.command.pressesReturn {
            guard review.check(desktop: desktop, focus: target, frame: frame, sameReply: review.turn == context.turn),
                  !review.isSearch || frames.latest?.differsMaterially(from: frame) == false else {
                throw Refusal(code: "unconfirmed_text",
                              message: "Return withheld. Check the full text and highlighted result on the new image before proceeding.",
                              reason: .staleTarget)
            }
        }
        try user()
        // Without a picture of the screen nothing can be checked.
        if step.command.sendsInput, frames.latest == nil { throw Rejection.streamStalled }
        if step.command.usesKeyboard { try checkKeyboard(context, has: target.element) }
        // Something may have opened over the target since the last accessibility query: a menu, alert or popover.
        if !points.isEmpty, !holding {
            let now = desktop.windows()
            let seen = step.command.isPointer ? context.windows.filter { !$0.isOwn } : nil
            for (point, before) in zip(points, fronts) {
                // A popup may have appeared during the Accessibility query
                // itself, between the quick guard and the inspection snapshot.
                if WindowList.hit(at: point, in: now) != before ||
                    seen.map({ WindowList.hit(at: point, in: $0) != before }) == true {
                    throw Refusal(code: "window_changed", message: "something new is in front of the target; look at the new image",
                                  reason: .windowChanged)
                }
            }
        }
        let started = nowMs(), latest = frames.latest, windows = step.command.usesKeyboard ? desktop.windows() : []
        let front = desktop.frontApp()?.pid
        // What had the keyboard before a click, so typing can tell whether the click moved it.
        let before = step.command.isPointer ? desktop.focusedElement() : nil
        if case .click(_, _, .left) = step.command { beforeClick = frames.latest }
        var typed: Evidence?
        if case .type(let text) = step.command, !text.contains(where: { $0.isNewline || $0 == "\t" }), let element = target.element,
           let field = desktop.text(of: element) {
            typed = .typed(text, in: element, before: Self.occurrences(of: text, in: field))
        }
        if case .type = step.command {
            typingTarget = (inspected.app, target.isTextInput ? target.element : nil)
            if let field = typingTarget?.field { onTypingField(field, context) }
        }
        var destination = inspected.destination
        if context.retryingMenu {
            switch step.command {
            case .hold, .drag, .click(_, _, .double):
                throw Self.refuse("pointer_window", "use one checked menu action at this target", .windowChanged)
            default: break
            }
        }
        if let pid = desktop.applicationPID {
            try checkScope(context)
            if !holding, !points.isEmpty {
                guard destination?.pid == pid, destination?.alignCursor == false,
                      inspected.targets.allSatisfy({ $0.pid == nil || $0.pid == pid }) else {
                    throw Self.refuse("pointer_window", "the point is outside the selected app", .windowChanged)
                }
            }
        } else if !holding, speechRevision == nil, let point = points.first {
            destination = try pointerDestination(step, context, inspected: inspected, point: point, front: front)
        }
        try await inject(step, points, inspected: inspected, destination: destination, context: context)
        if case .wait = step.command {} else { earlyWakes = 0 }
        if let typed { evidence = typed }
        noteKeyboard(step.command, context, sentTo: target.element, at: started, latest: latest, windows: windows, front: front)
        switch step.command {
        case .click(_, _, let kind):
            if kind == .left, target.isTextInput { evidence = .focusing }
            lastClick = Click(turn: context.turn, target: target, pid: destination?.pid ?? inspected.app, focusBefore: before)
        case .wait, .scroll, .move: break
        // Tab, Return and most shortcuts move the keyboard on purpose; the clicked field no longer says where text goes.
        case .key(let chord): if !LiveKeys.keepsFocus(chord) { lastClick = nil }
        case .type(let text): if text.contains(where: { $0.isNewline || $0 == "\t" }) { lastClick = nil }
        case .openApp: (lastClick, evidence) = (nil, .confirmed) // it returns only once the app is in front
        default: lastClick = nil
        }
        return .executed(startedAt: started, finishedAt: nowMs(), changed: changed)
    }

    /// Check the capture, the inspected application and both input channels
    /// together. A lost background app never reverts to desktop input.
    private func checkScope(_ context: StepContext) throws {
        try desktop.checkSurface(context.frame, sink: sink)
        guard let pid = desktop.applicationPID else { return }
        guard context.front == pid, frames.latest?.geometry == context.frame.geometry else {
            throw Self.refuse("target_changed", "the selected app is no longer available on this display", .windowChanged)
        }
    }

    private struct Click {
        let turn: Int, target: LiveTarget, pid: Int32?, focusBefore: ElementRef?
        /// The keyboard had its time to follow this click. The next key does not wait again.
        var waited = false
    }

    /// The last click that ran, so typing that follows can be checked against the field it focused.
    private var lastClick: Click?

    /// A new task starts from whatever the user focused in the meantime.
    func forgetClick() { (lastClick, earlyWakes, keyboard, heldBack) = (nil, 0, nil, 0) }

    /// Where keys of one reply are meant to go: what the model saw, then what the reply's own commands made of it.
    /// Nil for what one of those commands may rightly have changed.
    private struct Keyboard {
        let turn: Int
        var front: Int32??, focus: ElementRef??
        /// The screen and windows the next key or wait is compared with.
        var frame: LiveFrame, windows: [WindowStamp]
        /// Set from an `open_app` that brought another app to the front to the first key after it: when that key may be
        /// sent. What changes until then is the app opening, as the model meant, so only the app in front is compared.
        var opening: Double?
        /// The reply has brought another app to the front, so points from the picture the model saw mean nothing any more.
        var hasSwitchedApp = false
        var afterLaunch = false
    }
    private var keyboard: Keyboard?
    /// Keys in a row that were held back because much of the screen had changed. The brain gives up after a few: a screen
    /// that never rests is no reason to press one blindly.
    private(set) var heldBack = 0

    /// Much of the screen is different: another page, or a dialog over a good part of it.
    func hasChangedMuch(since frame: LiveFrame) -> Bool {
        (frames.latest?.changedCells(since: frame) ?? 0) >= Signature.columns * Signature.rows / 4
    }

    private func expected(_ context: StepContext) -> Keyboard {
        if let keyboard, keyboard.turn == context.turn { return keyboard }
        return Keyboard(turn: context.turn, front: .some(context.front), focus: .some(context.focus),
                        frame: context.frame, windows: context.windows)
    }

    /// The reply of `turn` has brought another app to the front and pressed no key since.
    func isOpeningApp(in turn: Int) -> Bool { keyboard?.turn == turn && keyboard?.opening != nil }

    /// The reply of `turn` has brought another app to the front.
    func hasSwitchedApp(in turn: Int) -> Bool { keyboard?.turn == turn && keyboard?.hasSwitchedApp == true }

    /// A wait after `open_app` ends early for the sake of the next picture. A key that follows needs no picture but an app
    /// that is ready, so it gets the rest of the time the model asked for.
    private func finishOpening(_ context: StepContext) async throws {
        while let ready = expected(context).opening, case let left = ready - nowMs(), left > 0 {
            try await Task.sleep(nanoseconds: UInt64(min(left, 20) * 1_000_000))
            try user()
        }
    }

    /// A click is checked against the pixels and the window at its point. A key has no point, so what counts is what would
    /// take it now, and that the screen is still the one it was planned on. Looked at once, right before it is sent.
    private func checkKeyboard(_ context: StepContext, has focus: ElementRef?) throws {
        try desktop.checkApplicationKeyboard()
        let expected = expected(context)
        if let front = expected.front, desktop.frontApp()?.pid != front {
            throw Refusal(code: "front_app", message: "another app came to the front; look at the new image", reason: .focusChanged)
        }
        // Only a focus that could be read can have changed. Not being able to read it any more is a change too.
        if let planned = expected.focus, let seen = planned, focus != seen {
            throw Refusal(code: "focus_changed", message: "something else has the keyboard now; look at the new image", reason: .focusChanged)
        }
        if expected.opening != nil { return }
        // A small dialog may take the key although the same field is still said to have the keyboard. Windows of other apps
        // cannot: those come and go without meaning anything here.
        let seen = Set(expected.windows.map(\.id)), front = desktop.frontApp()?.pid
        if desktop.windows().contains(where: { $0.pid == front && !$0.isOwn && !seen.contains($0.id) }) {
            throw Refusal(code: "window_changed", message: "a new window opened; look at the new image", reason: .windowChanged)
        }
        if hasChangedMuch(since: expected.frame) {
            heldBack += 1
            throw Refusal(code: "stale", message: "much of the screen changed; look at the new image", reason: .staleTarget)
        }
    }

    /// What the next key of the reply may expect after `command`.
    /// `latest`, `windows` and `front`, the app in front, are from right before it was sent.
    private func noteKeyboard(_ command: LiveCommand, _ context: StepContext, sentTo focus: ElementRef?, at started: Double,
                              latest: LiveFrame?, windows: [WindowStamp], front: Int32?) {
        var next = expected(context)
        let stays: Bool
        switch command {
        case .wait(let ms):
            if wokeEarly, isOpeningApp(in: context.turn) { keyboard?.opening = started + Double(ms) }
            return
        case .scroll, .move: return
        case .key(let chord): stays = LiveKeys.keepsFocus(chord)
        case .type(let text): stays = !text.contains { $0.isNewline || $0 == "\t" }
        default: stays = false
        }
        if command.usesKeyboard { (heldBack, next.front) = (0, .some(desktop.frontApp()?.pid)) } else { next.front = nil }
        next.opening = nil
        next.afterLaunch = false
        if case .openApp = command { next.afterLaunch = true }
        if case .openApp = command, let opened = desktop.frontApp()?.pid, opened != front {
            // It returns only once the app is in front, and the keys that follow are meant for that app. An app that was in
            // front already has not opened: what changed in it since the picture is news to the model.
            (next.front, next.opening, next.hasSwitchedApp) = (.some(opened), started, true)
        } else if command.usesKeyboard, expected(context).opening != nil, let latest {
            // From here on a change is no longer the app opening.
            (next.frame, next.windows) = (latest, windows)
        }
        // What took this key takes the next one too, also after a click: anything else has come in between.
        next.focus = stays && focus != nil ? .some(focus) : nil
        keyboard = next
    }

    /// Why the keyboard is not where the last click should have put it. Nil when it is, or when no click says otherwise.
    /// A click on something that could not be read says nothing about where the keyboard should be.
    private func focusDoubt(_ step: Step, focus: LiveTarget, turn: Int) -> String? {
        guard let last = lastClick, last.target.isKnown, focus.isKnown, !focus.isRelated(to: last.target) else { return nil }
        let types: Bool
        if case .type = step.command { types = true } else { types = false }
        let edits = LiveKeys.edits(step.command)
        if last.target.isTextInput {
            return last.turn == turn || edits
                ? "keyboard focus is not on the field that was clicked; look at the new image and click the field again" : nil
        }
        // A button or icon may open a field. In the same turn that counts only if the click visibly moved the
        // keyboard into a text field; in a later turn the model has seen the screen since the click.
        guard edits, last.turn == turn else { return nil }
        if focus.isTextInput || !types, focus.element != last.focusBefore { return nil }
        return "the click did not put the keyboard in a text field; look at the new image before typing"
    }

    /// Let a transient launch panel disappear or Accessibility catch up to the
    /// foreground app. Never adopt a new window as the planned keyboard target.
    private func waitForLaunchFocus(_ context: StepContext) async throws {
        let plan = expected(context)
        guard let pid = plan.front ?? context.front else { return }
        let known = Set(plan.windows.map(\.id))
        let deadline = nowMs() + 450
        while nowMs() < deadline, desktop.frontApp()?.pid == pid, !desktop.secureInput {
            let focus = desktop.focus()
            if focus.isPassword == true { throw Rejection.secureField }
            let pending = focus.pid.map { $0 != pid } ?? false
            let panel = plan.opening == nil && desktop.windows().contains {
                $0.pid == pid && !$0.isOwn && !known.contains($0.id)
            }
            if !pending && !panel { return }
            try await Task.sleep(for: .milliseconds(20))
            try user()
        }
    }

    /// Apps move keyboard focus a moment after the click is posted, so typing in the same turn waits briefly for it.
    private func waitForFocus(_ step: Step, turn: Int) async throws {
        guard step.command.usesKeyboard else { return }
        let released = nowMs() + 300
        while desktop.ownsKeyboard, nowMs() < released {
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
        // Counted from here: an app is asked for its tree only once, so it must get the whole time to build it.
        let deadline = nowMs() + 300
        guard let last = lastClick, last.turn == turn else {
            // An app that hides its tree builds it a moment after being asked, so a password field in it is still recognized.
            guard LiveKeys.edits(step.command), !desktop.focus().isKnown, let front = desktop.frontApp(),
                  !LiveHardLines.isBlocked(bundleID: front.bundleID), desktop.wakeAccessibility(pid: front.pid) else { return }
            while nowMs() < deadline, !desktop.focus().isKnown {
                try await Task.sleep(nanoseconds: 10_000_000)
                try user()
            }
            return
        }
        guard !last.waited else { return }
        // A known clicked field can finish activating after a page redraw.
        // Allow the extra time only when we can identify the intended field.
        let focusDeadline = deadline + (last.target.isTextInput ? 400 : 0)
        while nowMs() < focusDeadline {
            let focus = desktop.focus()
            if focus.isPassword == true || desktop.secureInput { throw Rejection.secureField }
            // The same here: it has the rest of this wait to build its tree.
            if !focus.isKnown, let pid = desktop.frontApp()?.pid { _ = desktop.wakeAccessibility(pid: pid) }
            // After a click on something unreadable, only a focus that moved shows that the click has arrived.
            if focus.isKnown, last.target.isKnown || focus.element != last.focusBefore,
               desktop.frontApp()?.pid == last.pid ?? focus.pid {
                if focusDoubt(step, focus: focus, turn: turn) == nil { return }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
        lastClick?.waited = true
    }

    /// The capsule covers a point the model means to reach. Only the model's own commands come here, never the user's
    /// pointer. It moves away, and the command goes on once the window list no longer shows it there. If it is still
    /// there after half a second, the usual checks refuse the command.
    private func clearCapsule(from points: [CGPoint]) async throws {
        guard !points.isEmpty, let capsule = desktop.capsule, let id = capsule.windowID else { return }
        func covers() -> Bool {
            let windows = desktop.windows()
            return points.contains { point in windows.contains { $0.id == id && $0.bounds.contains(point) } }
        }
        guard covers() else { return }
        capsule.moveAside()
        let deadline = nowMs() + 500
        while covers(), nowMs() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            try user()
        }
    }

    /// The quick stale check: newest frame in memory versus the one the model saw, plus the window under the point.
    private func guardPoint(_ step: Step, _ context: StepContext) throws -> Double {
        let started = nowMs()
        let now = desktop.windows()
        // The picture leaves out Glance's own windows, so the model saw what was below them.
        let seen = context.windows.filter { !$0.isOwn }
        var worst = 0.0
        for (x, y) in step.coordinates {
            guard let point = context.frame.geometry.point(x, y) else { continue }
            // Compares whatever is really in front, at any layer, and the normal window below it.
            let hit = WindowList.hit(at: point, in: now)
            if hit.top?.isOwn != true, hit != WindowList.hit(at: point, in: seen) {
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            }
            let verdict = quick.check(seen: context.frame, latest: frames.latest, pixel: CGPoint(x: x, y: y),
                                      windowThen: WindowList.top(at: point, in: seen),
                                      windowNow: hit.top)
            switch verdict {
            case .clear(let fraction): worst = max(worst, fraction)
            case .stale(let fraction):
                onGuard(nowMs() - started)
                throw Refusal(code: "stale", message: "the screen changed at the target; look at the new image",
                              reason: .staleTarget, changed: fraction)
            case .windowChanged:
                onGuard(nowMs() - started)
                throw Refusal(code: "window_changed", message: "another window is now at the target; look at the new image",
                              reason: .windowChanged)
            case .ownWindow:
                onGuard(nowMs() - started)
                throw Refusal(code: "own_window", message: "Glance's own window is at the target", reason: .ownWindow)
            }
        }
        onGuard(nowMs() - started)
        return worst
    }

    private struct Inspection {
        /// One for each point, or what has the keyboard.
        var targets: [LiveTarget] = []
        var fronts: [WindowList.Hit] = []
        /// The app the command acts on: the owner of what is under the point, or the app with the keyboard.
        var app: Int32?

        var destination: PointerDestination? {
            guard let app, let hit = fronts.first else { return nil }
            guard let window = hit.front?.pid == app ? hit.front : hit.top, window.pid == app else { return nil }
            return PointerDestination(pid: app, window: window.id, origin: window.bounds.origin)
        }
    }

    private func pointerDestination(_ step: Step, _ context: StepContext, inspected: Inspection,
                                    point: CGPoint, front: Int32?) throws -> PointerDestination? {
        let direct = inspected.destination
        let menu = menuTarget || step.name == "menu" || context.followingMenu
        switch step.command {
        case .click where humanizeInput: break
        case .move where context.alignMenuPointer: break
        case .click(_, _, .right) where context.alignMenuPointer: break
        case .click(_, _, .left) where context.alignMenuPointer && menu: break
        default: return direct
        }
        guard let expected = context.front, let hit = inspected.fronts.first else {
            if menu { throw Self.refuse("not_in_front", "no foreground app was confirmed", .windowChanged) }
            return direct
        }
        // A composited window can cover the whole display while passing mouse
        // events through. EventSink repeats this hit test before posting.
        let recipient = hit.receiver(desktop.pointerWindow(at: point))
        let target = inspected.targets[0]
        // An ordinary move or right-click over a known background window
        // keeps its independent pointer. Never fall back after a menu miss.
        if !menu, let direct, direct.pid != expected, direct.window == recipient?.id,
           target.pid == nil || target.pid == direct.pid { return direct }
        guard desktop.display() == context.frame.geometry.display else { throw Rejection.displayChanged }
        guard front == expected else {
            throw Self.refuse("not_in_front", "the foreground app changed", .windowChanged)
        }
        guard let recipient, recipient.receivesPointer(for: expected, target: target, display: context.frame.geometry.display) else {
            throw Self.refuse("pointer_window", "the mouse would not reach the expected window", .windowChanged)
        }
        if let pid = target.pid, pid != expected {
            throw Self.refuse("target_changed", "the control belongs to another app", .windowChanged)
        }
        if LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: expected)) { throw Rejection.blockedApp }
        var destination = PointerDestination(pid: expected, window: recipient.id, origin: recipient.bounds.origin)
        destination.alignCursor = true
        return destination
    }

    /// A normal window in front owns the click. Under a higher layer, which may be a panel or only a
    /// click-through overlay, Accessibility says what is really there.
    private static func app(at hit: WindowList.Hit, target: LiveTarget) -> Int32? {
        if let front = hit.front, front.layer == 0 { return front.pid }
        return target.pid ?? hit.front?.pid ?? hit.top?.pid
    }

    private static func refuse(_ code: String, _ message: String, _ reason: Rejection) -> Refusal {
        Refusal(code: code, message: message, reason: reason)
    }

    /// Hard lines first, then what is known about the target. One that cannot be read is no reason to refuse, so a password
    /// field in an app without Accessibility is caught only while secure input is on.
    private func inspect(_ step: Step, _ points: [CGPoint], turn: Int)
        throws -> Inspection {
        let own = getpid()
        switch step.command {
        case .click, .drag, .scroll, .move, .hold, .release:
            let windows = desktop.windows()
            for point in points {
                let window = WindowList.top(at: point, in: windows)
                if window?.isOwn == true { throw Self.refuse("own_window", "Glance's own window is at the target", .ownWindow) }
                if LiveHardLines.isBlocked(bundleID: window.flatMap { desktop.bundleID(pid: $0.pid) }) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
            }
            let targets = points.map(desktop.target(at:))
            // Taken after the accessibility queries, so anything that opens over the target later is caught before posting.
            let after = desktop.windows()
            let fronts = points.map { WindowList.hit(at: $0, in: after) }
            if fronts.contains(where: { $0.front?.isOwn == true || $0.top?.isOwn == true }) {
                throw Self.refuse("own_window", "Glance's own window is at the target", .ownWindow)
            }
            // A blocked app's floating panel counts too, also when Accessibility cannot read it.
            if fronts.contains(where: { $0.front.map { LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: $0.pid)) } == true }) {
                throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
            }
            for target in targets {
                if target.pid == own { throw Self.refuse("own_window", "Glance's own window is at the target", .ownWindow) }
                if let pid = target.pid, LiveHardLines.isBlocked(bundleID: desktop.bundleID(pid: pid)) {
                    throw Self.refuse("blocked_app", "this app is off limits", .blockedApp)
                }
                if target.isPassword == true, step.command.isPointer {
                    throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
                }
            }
            unreadable = !targets.allSatisfy(\.isKnown)
            return Inspection(targets: targets, fronts: fronts, app: Self.app(at: fronts[0], target: targets[0]))
        case .type, .key:
            if case .key(let chord) = step.command, LiveHardLines.isBlocked(chord) {
                throw Self.refuse("blocked_key", "that shortcut is off limits", .blockedKey)
            }
            let front = desktop.frontApp()
            if LiveHardLines.isBlocked(bundleID: front?.bundleID) { throw Self.refuse("blocked_app", "this app is off limits", .blockedApp) }
            var focus = desktop.focus()
            if desktop.secureInput { focus.isPassword = true }
            if focus.isPassword == true {
                throw Self.refuse("password", "password entry is active; the user must do this", .secureField)
            }
            if focus.pid == own || front?.pid == own || desktop.ownsKeyboard {
                throw Self.refuse("own_window", "Glance has the keyboard; type into the target app", .ownWindow)
            }
            guard let front else { throw Self.refuse("unknown_target", "no app has the keyboard", .unknownTarget) }
            if let pid = focus.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "keyboard focus is in another app; look at the new image", .focusChanged)
            }
            unreadable = !focus.isKnown
            // Typing right after a click must land in what that click focused, not some other field or app.
            if let pid = lastClick?.pid, pid != front.pid {
                throw Self.refuse("focus_changed", "another app has the keyboard since the click; look at the new image", .focusChanged)
            }
            if let message = focusDoubt(step, focus: focus, turn: turn) { throw Self.refuse("focus_changed", message, .focusChanged) }
            return Inspection(targets: [focus], app: front.pid)
        default:
            return Inspection()
        }
    }

    private func inject(_ step: Step, _ points: [CGPoint], inspected: Inspection,
                        destination: PointerDestination?, context: StepContext) async throws {
        let run = context.run
        switch step.command {
        case .wait(let ms): try await wait(ms, seen: expected(context).frame)
        case .openApp(let name):
            if LiveHardLines.isBlocked(bundleID: name) {
                throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
            }
            try await desktop.openApp(name) {
                try gate.start(run: run, sink: sink, revision: speechRevision, $0)
                notePost()
            }
            guard gate.isCurrent(run) else { throw Rejection.superseded }
        case .click(_, _, let kind):
            if humanizeInput, let destination, destination.alignCursor,
               let pointer = sink as? any SystemPointerSink, let start = pointer.pointerLocation,
               let path = PointerGlide(from: start, to: points[0], display: context.frame.geometry.display,
                                       speed: pointerSpeed()) {
                let menu = menuTarget || context.followingMenu || step.name == "menu"
                try await glide(pointer, along: path, target: destination, context: context, quiet: menu)
                try await humanPause(0.025...0.065)
                try recheckClick(step, points, inspected, context)
            }
            switch kind {
            case .left: try await press(.click(points[0], count: 1), run: run, destination: destination)
            case .right: try await press(.rightClick(points[0]), run: run, destination: destination)
            case .double:
                try await press(.click(points[0], count: 1), run: run, destination: destination)
                if humanizeInput {
                    try await humanPause(0.065...0.145)
                    try recheckClick(step, points, inspected, context)
                }
                try await press(.click(points[0], count: 2), run: run, destination: destination)
            }
        case .drag:
            var last = points[0]
            try post(.dragDown(last), run: run, destination: destination)
            defer { gate.release(run: run) } // never leave the button held, even when stopped
            try await slide(from: last, to: points[1], run: run) { last = $0 }
            try post(.dragUp(last), run: run)
        case .hold:
            try post(.dragDown(points[0]), run: run, destination: destination)
            heldAt = points[0]
        case .move:
            guard gate.isHolding else { return try post(.move(points[0]), run: run, destination: destination) }
            try await slide(from: heldAt, to: points[0], run: run) { heldAt = $0 }
        case .release:
            try await slide(from: heldAt, to: points[0], run: run) { heldAt = $0 }
            try post(.dragUp(points[0]), run: run)
        case .scroll(_, _, let direction, let amount):
            try post(.scroll(points[0], lines: direction == .down ? amount : -amount), run: run, destination: destination)
        case .key(let chord): try await press(.key(chord), run: run)
        case .type(let text): try await type(text, target: inspected.targets[0], run: run)
        case .listApps, .inspect, .askUser, .note, .rewriteNotes, .draw, .figure, .answer, .done, .finish, .cancelCurrentTask: break // the brain's own
        }
    }

    private var heldAt = CGPoint.zero

    private func recheckClick(_ step: Step, _ points: [CGPoint], _ inspected: Inspection,
                              _ context: StepContext) throws {
        try checkScope(context)
        guard desktop.display() == context.frame.geometry.display else { throw Rejection.displayChanged }
        guard frames.latest != nil else { throw Rejection.streamStalled }
        let current = try inspect(step, points, turn: context.turn)
        if context.expectedClick != nil, desktop.ownsKeyboard { throw Rejection.focusChanged }
        if let field = context.requiredField, desktop.focusedElement() != field { throw Rejection.focusChanged }
        guard current.fronts == inspected.fronts, current.app == inspected.app,
              current.targets == inspected.targets else { throw Rejection.staleTarget }
        _ = try guardPoint(step, context)
        try user()
    }

    /// Normal clicks send real mouseMoved events along the curve; native menus reposition
    /// quietly so passing over rows cannot open or hover unrelated controls. Interpolate by
    /// elapsed time so a delayed frame never queues a burst of moves or extends the flight.
    private func glide(_ pointer: any SystemPointerSink, along path: PointerGlide,
                       target: PointerDestination, context: StepContext, quiet: Bool = false) async throws {
        let began = nowMs()
        var elapsed = 0.0
        while elapsed < path.durationMs {
            let tick = min(8, path.durationMs - elapsed)
            if typingDelayScale > 0 {
                try await Task.sleep(for: .milliseconds(tick * typingDelayScale))
                elapsed = (nowMs() - began) / typingDelayScale
            } else {
                // Keep every cancellation checkpoint in zero-delay tests.
                elapsed += tick
            }
            try user()
            guard desktop.display() == context.frame.geometry.display else { throw Rejection.displayChanged }
            guard desktop.frontApp()?.pid == target.pid else { throw Rejection.windowChanged }
            let t = min(1, elapsed / path.durationMs)
            let point = path.point(at: t)
            try gate.start(run: context.run, sink: pointer, revision: speechRevision) {
                if quiet { try pointer.warpPointer(at: point) }
                else { try pointer.positionPointer(at: point) }
            }
        }
    }

    /// Apps follow a drag only when the pointer passes through the points between.
    private func slide(from start: CGPoint, to end: CGPoint, run: Int, _ at: (CGPoint) -> Void) async throws {
        guard start != end else { return }
        for step in 1...12 {
            try await Task.sleep(nanoseconds: 12_000_000)
            try user()
            let part = CGFloat(step) / 12
            let point = step == 12 ? end : CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)
            try post(.dragMove(point), run: run)
            at(point)
        }
    }

    private func press(_ action: InputAction, run: Int, destination: PointerDestination? = nil, dwellScale: Double = 1) async throws {
        guard humanizeInput, let release = try gate.beginPress(action, run: run, sink: sink,
            revision: speechRevision, destination: destination) else {
            return try post(action, run: run, destination: destination)
        }
        defer { gate.releasePress(release) }
        recordPost(action, destination: destination)
        // The press has already happened. Count it even when cancellation shortens the dwell.
        try? await Task.sleep(nanoseconds: UInt64(release.delay * dwellScale * 1_000_000_000))
    }

    private func post(_ action: InputAction, run: Int, destination: PointerDestination? = nil) throws {
        try gate.post(action, run: run, sink: sink, revision: speechRevision, destination: destination)
        recordPost(action, destination: destination)
    }

    private func recordPost(_ action: InputAction, destination: PointerDestination?) {
        systemPointer = destination?.alignCursor == true
        notePost()
        switch action {
        case .key, .text: break
        default: desktop.capsule?.pointerPosted(action)
        }
    }

    private func notePost() {
        let time = nowMs()
        posted = (posted?.first ?? time, (posted?.count ?? 0) + 1)
        didPost(time)
    }

    /// True when the last wait ended because the screen changed. Whatever the model planned after it assumed the
    /// full wait and the old screen, so the brain must drop that and look again.
    private(set) var wokeEarly = false
    private var earlyWakes = 0

    /// A change invalidates the remaining lines immediately. Coalesce frames of a transition before
    /// requesting the next decision. Continuous motion gets a bounded observation window, never a blind sleep.
    private func wait(_ ms: Int, seen: LiveFrame) async throws {
        wokeEarly = false
        let deadline = nowMs() + Double(ms)
        var checked = seen.id
        while true {
            try user()
            let confirmed = frames.checkedAt
            if let latest = frames.latest, latest.id != checked {
                checked = latest.id
                if latest.differsMaterially(from: seen) {
                    // At 30 Hz, 32 ms can end between two animation frames. Give
                    // ongoing motion a bounded chance to finish before another
                    // request, and credit a result already confirmed during inference.
                    let quiet = [liveMode ? 42.0 : 32.0, 50, 100, 140][min(earlyWakes, 3)]
                    let budget = liveMode ? max(250, quiet * 3) : quiet * 3
                    let limit = min(deadline, nowMs() + budget)
                    let settled = liveMode && latest.geometry == seen.geometry &&
                        latest.held(for: quiet, checkedAt: confirmed, after: seen.capturedAt)
                    var last = latest, since = nowMs()
                    while !settled, nowMs() < limit, nowMs() - since < quiet {
                        try await Task.sleep(for: .milliseconds(8))
                        try user()
                        if let next = frames.latest, next.id != last.id, next.differsMaterially(from: last) {
                            (last, since) = (next, nowMs())
                        }
                    }
                    earlyWakes += 1
                    wokeEarly = true
                    return
                }
            }
            let left = deadline - nowMs()
            guard left > 0 else { break }
            try await Task.sleep(for: .milliseconds(min(left, 12)))
        }
        earlyWakes = 0
    }

    private func type(_ text: String, target: LiveTarget, run: Int) async throws {
        struct TypeStep {
            let value: String?
            let action: InputAction
            let counts: Bool
            let gap: Double?
            let dwellScale: Double
        }
        let app = desktop.frontApp()?.pid, pieces = Self.pieces(of: text, humanized: humanizeInput)
        let steps: [TypeStep]
        if humanizeInput {
            let planned = humanTypist.plan(pieces, wpm: typingWPM())
            steps = planned.steps.map { step in
                switch step.kind {
                case .text(let value):
                    let action: InputAction = value == "\n" ? .key(KeyChord("return")!)
                        : value == "\t" ? .key(KeyChord("tab")!) : .text(value)
                    return TypeStep(value: value, action: action, counts: step.countsAsTyped,
                                    gap: step.gap, dwellScale: step.dwellScale)
                case .delete:
                    return TypeStep(value: nil, action: .key(KeyChord("delete")!), counts: false,
                                    gap: step.gap, dwellScale: step.dwellScale)
                }
            }
        } else {
            steps = pieces.map { piece in
                let action: InputAction = piece == "\n" ? .key(KeyChord("return")!)
                    : piece == "\t" ? .key(KeyChord("tab")!) : .text(piece)
                return TypeStep(value: piece, action: action, counts: true, gap: nil, dwellScale: 1)
            }
        }
        var field = target.element, typed = 0, pendingTypo = false
        do {
            for (index, step) in steps.enumerated() {
                let checkedAt = nowMs()
                try user()
                if index > 0 { try desktop.checkApplicationKeyboard() }
                guard desktop.frontApp()?.pid == app else {
                    throw Refusal(code: "front_app", message: "another app came to the front while typing", reason: .focusChanged)
                }
                if desktop.ownsKeyboard {
                    throw Refusal(code: "own_window", message: "Glance has the keyboard; type into the target app", reason: .ownWindow)
                }
                if desktop.secureInput {
                    throw Refusal(code: "password", message: "password entry is active; the user must do this", reason: .secureField)
                }
                // The rest of the text must not follow the keyboard into another field of the same app.
                if target.isKnown {
                    let now = desktop.focusedElement()
                    if let field, field != now {
                        throw Refusal(code: "focus_changed", message: "keyboard focus moved while typing; look at the new image",
                                      reason: .focusChanged)
                    }
                    field = now
                }
                let overhead = (nowMs() - checkedAt) / 1000
                try await press(step.action, run: run, dwellScale: step.dwellScale)
                if let value = step.value {
                    // A multiline edit must stay in the same document after Return.
                    if value == "\t" || (value == "\n" && field?.role != "AXTextArea") { field = nil }
                    if step.counts { typed += value.count; pendingTypo = false }
                    else { pendingTypo = true }
                } else if case .key(let chord) = step.action, chord.key == "delete" {
                    pendingTypo = false
                }
                if index < steps.count - 1 {
                    if let gap = step.gap {
                        // Account for focus checks without ever catching up in a burst.
                        try await humanPause(max(gap / 2, gap - overhead))
                    } else {
                        try await Task.sleep(nanoseconds: 4_000_000)
                    }
                }
            }
        } catch {
            guard typed > 0 || pendingTypo else { throw error }
            // The model must know what is already in the field, or it types it twice.
            let refusal = error as? Refusal, rejection = error as? Rejection
            let remainder = pendingTypo ? " plus one mistyped character" : ""
            throw Refusal(code: refusal?.code ?? rejection?.rawValue ?? "cancelled",
                          message: "only the first \(typed) of \(text.count) characters were typed\(remainder): "
                            + (refusal?.message ?? rejection?.text ?? "interrupted"),
                          reason: refusal?.reason ?? rejection ?? .cancelled)
        }
    }

    /// Recheck focus between batches of at most 8 characters and 20 UTF-16 units.
    /// The sink sends a key pair per character. Line breaks and tabs stand alone.
    /// Humanized typing sends one grapheme per check so every key has its own dwell and flight time.
    nonisolated static func pieces(of text: String, humanized: Bool = false) -> [String] {
        if humanized {
            return text.compactMap { character in
                if character.isNewline { return "\n" }
                if character == "\t" { return "\t" }
                guard !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return String(character)
            }
        }
        var pieces: [String] = [], current = ""
        for character in text {
            let single = character.isNewline ? "\n" : character == "\t" ? "\t" : nil
            if single != nil || current.count == 8 || current.utf16.count + character.utf16.count > 20 {
                if !current.isEmpty { pieces.append(current) }
                current = ""
            }
            if let single { pieces.append(single) } else if !character.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) { current.append(character) }
        }
        return current.isEmpty ? pieces : pieces + [current]
    }
}

/// The real Mac behind `LiveDesktop`.
@MainActor public final class SystemDesktop: LiveDesktop {
    private weak var panel: LiveCapsule?
    private let application: NSRunningApplication?
    private let displayID: CGDirectDisplayID?
    public let applicationPID: Int32?
    // A background click should not draw the avatar over unrelated work.
    public var capsule: LiveCapsule? { application == nil ? panel : nil }

    public init(capsule: LiveCapsule? = nil, application: NSRunningApplication? = nil, displayID: CGDirectDisplayID? = nil) {
        panel = capsule
        self.application = application
        self.displayID = displayID
        applicationPID = application?.processIdentifier
    }

    public func locations(of label: String, in frame: LiveFrame) async -> [CGPoint] {
        await LocalRecognition.find(label, in: frame)
    }

    public func target(at point: CGPoint) -> LiveTarget { LiveAccessibility.target(at: point, in: applicationPID) }
    public func focus() -> LiveTarget { LiveAccessibility.focus(in: applicationPID) }
    public var focusedWindowFrame: CGRect? { applicationPID.flatMap { LiveAccessibility.focusedWindow(in: $0) } }
    public func focusedElement() -> ElementRef? { LiveAccessibility.focusedElement(in: applicationPID) }
    public func wakeAccessibility(pid: Int32) -> Bool {
        (applicationPID == nil || applicationPID == pid) && LiveAccessibility.voiceOver.expose(pid)
    }
    public func display() -> CGRect { CGDisplayBounds(displayID ?? CGMainDisplayID()) }
    public func frontApp() -> (pid: Int32, bundleID: String?)? {
        if let application, let pid = applicationPID {
            guard let displayID, CGDisplayIsActive(displayID) != 0, displayID != CGMainDisplayID(),
                  CGDisplayIsInMirrorSet(displayID) == 0,
                  !application.isTerminated, !application.isHidden, application.processIdentifier == pid else { return nil }
            return (pid, application.bundleIdentifier)
        }
        return NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.bundleIdentifier) }
    }
    public func bundleID(pid: Int32) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    public func pointerWindow(at point: CGPoint) -> Int? {
        if applicationPID != nil { return WindowList.front(at: point, in: windows())?.id ?? 0 }
        let cocoa = PointerDestination.appKitPoint(point, primary: display())
        return NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0)
    }
    /// Every window in its real front-to-back order, so Glance's own windows block a click only where they are
    /// in front. Click-through ones, such as tooltips, never receive a click and are left out.
    public func windows() -> [WindowStamp] {
        if let pid = applicationPID {
            guard frontApp() != nil else { return [] }
            let bounds = display()
            return WindowList.snapshot().filter { $0.pid == pid && !$0.isOwn && $0.layer >= 0 && $0.bounds.intersects(bounds) }
        }
        let clickThrough = (NSApp?.windows ?? []).filter(\.ignoresMouseEvents).map(\.windowNumber)
        return WindowList.clickable(WindowList.snapshot(), clickThrough: Set(clickThrough))
    }

    public var secureInput: Bool { IsSecureEventInputEnabled() }
    public var ownsKeyboard: Bool { (NSApp?.windows ?? []).contains { $0.isVisible && $0.isKeyWindow } }

    public func text(of field: ElementRef) -> String? {
        guard !secureInput, applicationPID == nil || applicationPID == field.pid else { return nil }
        return LiveAccessibility.text(of: field)
    }
    public func apps() -> [String] {
        if let application { return application.localizedName.map { [$0] } ?? [] }
        let front = NSWorkspace.shared.frontmostApplication
        let names = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0 != front }.compactMap(\.localizedName)
        return (front?.localizedName).map { [$0] + names } ?? names
    }

    public func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {
        if let application {
            guard frontApp() != nil,
                  [application.localizedName, application.bundleIdentifier, application.bundleURL?.deletingPathExtension().lastPathComponent]
                    .compactMap({ $0 }).contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw Refusal(code: "no_app", message: "only the selected app is available in this session", reason: .unknownTarget)
            }
            // It is already the target. Do not ask Workspace to activate it.
            try commit {}
            return
        }
        guard let url = Self.findApp(name) else {
            throw Refusal(code: "no_app", message: "no app named \(name.prefix(40))", reason: .unknownTarget)
        }
        if LiveHardLines.isBlocked(bundleID: Bundle(url: url)?.bundleIdentifier) {
            throw Refusal(code: "blocked_app", message: "this app is off limits", reason: .blockedApp)
        }
        let (results, result) = AsyncStream<Bool>.makeStream()
        try commit {
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                result.yield(error == nil)
                result.finish()
            }
        }
        for await opened in results where !opened {
            throw Refusal(code: "open_failed", message: "could not open \(name.prefix(40))", reason: .inputFailed)
        }
        try Task.checkCancellation()
        // The next command usually types, and until the switch is complete another app still has the keyboard.
        let identifier = Bundle(url: url)?.bundleIdentifier
        func isInFront() -> Bool {
            guard let front = NSWorkspace.shared.frontmostApplication else { return false }
            return front.bundleURL?.standardizedFileURL == url.standardizedFileURL
                || (identifier != nil && front.bundleIdentifier == identifier)
        }
        for _ in 0..<150 where !isInFront() { try await Task.sleep(nanoseconds: 10_000_000) }
        guard isInFront() else {
            throw Refusal(code: "not_in_front", message: "\(name.prefix(40)) did not come to the front yet; look at the new image",
                          reason: .focusChanged)
        }
    }

    public func openSite(_ url: URL, browser: String?, commit: (() -> Void) throws -> Void) async throws {
        guard applicationPID == nil else { throw Rejection.unknownTarget }
        let workspace = NSWorkspace.shared
        let app = browser.map { workspace.urlForApplication(withBundleIdentifier: $0) } ?? workspace.urlForApplication(toOpen: url)
        guard let app, let id = Bundle(url: app)?.bundleIdentifier, VoiceNavigation.browsers.contains(id),
              browser == nil || id == browser, !LiveHardLines.isBlocked(bundleID: id),
              url.scheme == "https", VoiceNavigation.sites.values.contains(url.absoluteString)
        else { throw Rejection.unknownTarget }
        let (results, result) = AsyncStream<Bool>.makeStream()
        try commit {
            workspace.open([url], withApplicationAt: app, configuration: .init()) { _, error in
                result.yield(error == nil)
                result.finish()
            }
        }
        for await opened in results where !opened { throw Rejection.inputFailed }
        try Task.checkCancellation()
    }

    static func findApp(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && $0.localizedName?.lowercased() == wanted }) { return running.bundleURL }
        if let id = VoiceNavigation.browserIDs[name], let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return url
        }
        let files = FileManager.default
        for folder in ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"] {
            for file in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let path = folder + "/" + file
                let names = [String(file.dropLast(4)), files.displayName(atPath: path)]
                    .map { $0.lowercased().replacingOccurrences(of: ".app", with: "") }
                if names.contains(wanted) { return URL(fileURLWithPath: path) }
            }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: name)
    }
}
