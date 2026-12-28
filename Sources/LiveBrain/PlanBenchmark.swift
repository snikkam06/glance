import AppKit
import CoreText
import Providers
import SkySteerCore

enum BenchmarkScene: String {
    case simple, correction, ambiguous, moved, sequence, recall
    /// Several pages at the size of a real capture. See `BenchmarkPage`.
    case visual, menu, form, browser, long
    /// Stopped in the middle, then a new task on the same screen.
    case cancel

    /// Inputs that finish the scene. The picture after the last one shows Complete.
    var steps: Int { BenchmarkPage.pages(self).map { $0.count - 1 } ?? (self == .sequence ? Self.order.count : 2) }
    /// The order `sequence` asks for, which is not the one on screen.
    static let order = ["Cedar", "Alpha", "Delta", "Bravo"]
    private static let grid = ["Alpha", "Bravo", "Cedar", "Delta"]

    var instruction: String {
        switch self {
        case .simple: return "Click Next once. When the Finish button appears, click it once. Confirm when Complete is visible. Use only clicks."
        case .correction: return "Click Next, then choose the left option on the next screen. Check for Complete."
        case .ambiguous: return "Click Next, then click the blue option on the next screen. Check for Complete."
        case .sequence: return "Click Cedar, Alpha, Delta and Bravo in that order, each once. Check for Complete. Use only clicks."
        case .recall: return "Click Next, then select the option that matches the code shown next to Next. Check for Complete."
        case .moved: return "Click Next, then select the option with the larger number. Check for Complete."
        case .visual: return "Click the green triangle. On the next screen click the largest circle. Check for Complete."
        case .menu: return "Open the File menu and export as PDF. Check for Complete. Use only the pointer."
        case .form: return "Name the project Harbor 27 and create it. Check for Complete."
        case .browser: return "Go to harbor.example in this browser window. Check for Complete."
        case .long: return "Each screen names the button to press. Press it and go on until Complete is visible."
        case .cancel: return "Click Next, then wait for me."
        }
    }

    func labels(_ frame: Int) -> [String] {
        if self == .sequence { return frame < steps ? Self.grid : ["Complete"] }
        guard frame == 1 || frame == 3 else { return [BenchmarkScreen.labels[frame]] }
        switch self {
        case .simple, .sequence, .cancel: return ["Finish"]
        case .correction, .ambiguous: return ["Lake", "Hill"]
        case .recall: return ["4871", "4817"]
        case .moved: return frame == 1 ? ["825", "142"] : ["142", "825"]
        case .visual, .menu, .form, .browser, .long: return []
        }
    }
}

/// An opt-in test with actual inference but no desktop, permissions, application launch or OS input.
/// The only window is this in-memory diagram. All non-click actions fail.
final class BenchmarkScreen: LiveFrameSource, InputSink, @unchecked Sendable {
    static let bounds = CGRect(x: 0, y: 0, width: 960, height: 600)
    static let labels = ["Next", "Finish", "Complete"]
    static func rect(_ index: Int) -> CGRect {
        CGRect(x: [160, 560, 360][index], y: 248, width: 240, height: 104)
    }

    private let lock = NSLock()
    private let start = nowMs()
    private static let interval = 1000.0 / 30
    private var posts: [Double] = [], wrong = 0
    private let images: [LiveFrame]
    let scene: BenchmarkScene
    private var moveAt: Double?
    /// Nil for the older scenes, which are drawn from their labels.
    let pages: [BenchmarkPage]?
    private var typed = ""
    var bounds: CGRect { pages == nil ? Self.bounds : BenchmarkPage.bounds }
    private var clarified = false
    init(scene: BenchmarkScene = .simple) {
        self.scene = scene
        pages = BenchmarkPage.pages(scene)
        images = (0...(scene == .moved ? 3 : scene.steps)).map { Self.render($0, scene: scene) }
    }
    func scheduleMove() {
        lock.withLock { if moveAt == nil { moveAt = nowMs() + 120 } }
    }
    func clarify() { lock.withLock { clarified = true } }
    var secondInput: Double? { lock.withLock { posts.count == 2 ? posts.last : nil } }
    private func moved(_ time: Double) -> Bool { time >= (moveAt ?? .infinity) }
    static func buttons(_ scene: BenchmarkScene, _ frame: Int) -> [(String, CGRect)] {
        let labels = scene.labels(frame)
        if labels.count == 4 {
            return labels.enumerated().map { ($1, CGRect(x: $0 % 2 == 0 ? 160 : 560, y: $0 < 2 ? 120 : 376, width: 240, height: 104)) }
        }
        if scene == .sequence { return [(labels[0], rect(2))] }
        return labels.enumerated().map { ($1, rect(labels.count == 1 ? frame : $0)) }
    }
    var result: (step: Int, errors: Int) { lock.withLock { (posts.count, wrong) } }
    /// Of a text that arrives in pieces, what is there so far.
    var pending: String { lock.withLock { typed } }
    var firstInput: Double? { lock.withLock { posts.first } }
    var inputs: [Double] { lock.withLock { posts } }
    private func tick(_ time: Double) -> Int { Int((time - start) / Self.interval) }
    private func visible(at time: Double) -> Int { posts.filter { tick($0) < tick(time) }.count }
    var checkedAt: Double { start + Double(tick(nowMs())) * Self.interval }
    var latest: LiveFrame? {
        lock.withLock {
            // Draw on the next capture, then confirm on subsequent ticks. A synchronous
            // repaint inside perform would predate the brain's post-input timestamp.
            let step = visible(at: nowMs())
            let time = step == 0 ? start : start + Double(tick(posts[step - 1]) + 1) * Self.interval
            let shifted = step == 1 && moved(nowMs())
            let frame = images[shifted ? 3 : step]
            return LiveFrame(id: frame.id, jpeg: frame.jpeg, geometry: frame.geometry, capturedAt: shifted ? (moveAt ?? time) : time,
                             signature: frame.signature, pixels: frame.pixels, width: frame.width, height: frame.height)
        }
    }

    func perform(_ action: InputAction) throws {
        try lock.withLock {
            let now = nowMs(), step = posts.count
            if let pages {
                // A control can be used only once it has been drawn. Keys go to whatever has the keyboard, as on a Mac.
                let isDrawn: Bool
                if case .click(let point, _) = action { isDrawn = pages[visible(at: now)].item(at: point) != nil } else { isDrawn = true }
                guard step < scene.steps, isDrawn, let next = pages[step].accepts(action, typed: typed) else {
                    wrong += 1
                    throw Rejection.invalid
                }
                typed = next.typed
                if next.moves {
                    typed = ""
                    posts.append(now)
                }
                return
            }
            if scene == .sequence {
                guard step < scene.steps, case .click(let p, 1) = action,
                      Self.buttons(scene, 0).first(where: { $0.0 == BenchmarkScene.order[step] })?.1.contains(p) == true else {
                    wrong += 1
                    throw Rejection.invalid
                }
                posts.append(now)
                return
            }
            let allowed = step == 0 || scene == .simple || scene == .cancel || scene == .recall || (scene == .moved ? moved(now) : clarified)
            guard allowed, step < 2, visible(at: now) == step, case .click(let p, 1) = action, Self.rect(step).contains(p) else {
                wrong += 1
                throw Rejection.invalid
            }
            posts.append(now)
        }
    }

    static func render(_ index: Int, scene: BenchmarkScene = .simple) -> LiveFrame {
        let page = BenchmarkPage.pages(scene)?[index], bounds = page == nil ? Self.bounds : BenchmarkPage.bounds
        let width = Int(bounds.width), height = Int(bounds.height)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4 * width,
                            space: color, bitmapInfo: layout)!
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1))
        ctx.fill(bounds)
        if scene == .recall, index == 0 {
            // Only here, so the next screen has to be answered from memory.
            let code = CTLineCreateWithAttributedString(NSAttributedString(string: "Code 4817", attributes: [
                .font: NSFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: NSColor.black]))
            ctx.textPosition = CGPoint(x: 560, y: 288)
            CTLineDraw(code, ctx)
        }
        page?.draw(in: ctx)
        for (label, place) in page == nil ? buttons(scene, index) : [] {
            // The context counts from the bottom, the screen from the top.
            let button = CGRect(x: place.minX, y: bounds.height - place.maxY, width: place.width, height: place.height)
            let isDone = scene == .sequence ? index == scene.steps || BenchmarkScene.order.prefix(index).contains(label) : index == 2
            ctx.setFillColor(CGColor(red: 0.1, green: isDone ? 0.5 : 0.28, blue: isDone ? 0.23 : 0.78, alpha: 1))
            ctx.addPath(CGPath(roundedRect: button, cornerWidth: 12, cornerHeight: 12, transform: nil))
            ctx.fillPath()
            let title = NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: NSColor.white])
            let line = CTLineCreateWithAttributedString(title)
            ctx.textPosition = CGPoint(x: button.midX - CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: button.midY - 12)
            CTLineDraw(line, ctx)
        }
        let base = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let pixels = Array(UnsafeBufferPointer(start: base, count: width * height * 4))
        let signature = Signature.of(bgra: base, width: width, height: height, stride: width * 4)
        let jpeg = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .jpeg, properties: [.compressionFactor: 0.85])!
        return LiveFrame(id: index, jpeg: jpeg, geometry: LiveGeometry(display: bounds, pixels: bounds.size),
                         capturedAt: nowMs(), signature: signature, pixels: pixels, width: width, height: height)
    }
}

@MainActor final class BenchmarkDesktop: LiveDesktop {
    let screen: BenchmarkScreen
    private let controls = Dictionary(uniqueKeysWithValues: ["AXButton", "AXMenuItem", "AXTextField"].map { ($0, NSMutableDictionary()) })
    let buttons = (0...3).map { _ in ElementRef(pid: 42, role: "AXButton", object: NSObject()) }
    init(_ screen: BenchmarkScreen) { self.screen = screen }
    /// The page the app itself is on, which can be ahead of the picture.
    private var page: BenchmarkPage? { screen.pages.map { $0[min(screen.result.step, $0.count - 1)] } }
    /// The same control is the same element on every page.
    private func element(_ item: BenchmarkPage.Item) -> ElementRef? {
        guard let role = item.role, let known = controls[role] else { return nil }
        let object = known[item.label] as? NSObject ?? NSObject()
        known[item.label] = object
        return ElementRef(pid: 42, role: role, object: object)
    }
    private var field: BenchmarkPage.Item? { page.flatMap { page in page.items.first { $0.look == .field && $0.label == page.focused } } }
    func target(at point: CGPoint) -> LiveTarget {
        if let page {
            guard let item = page.item(at: point), let element = element(item) else { return LiveTarget(pid: 42) }
            return LiveTarget(label: item.label, isPassword: false, pid: 42, element: element)
        }
        guard let frame = screen.latest?.id, frame != screen.scene.steps else { return LiveTarget() }
        if screen.scene == .sequence {
            guard let slot = BenchmarkScreen.buttons(.sequence, frame).firstIndex(where: { $0.1.contains(point) }) else { return LiveTarget() }
            return LiveTarget(label: BenchmarkScreen.buttons(.sequence, frame)[slot].0, isPassword: false, pid: 42, element: buttons[slot])
        }
        for (label, rect) in BenchmarkScreen.buttons(screen.scene, frame) where rect.contains(point) {
            let slot = frame == 0 ? 0 : rect == BenchmarkScreen.rect(0) ? 2 : 1
            return LiveTarget(label: label, isPassword: false, pid: 42, element: buttons[slot])
        }
        return LiveTarget()
    }
    func locations(of label: String, in frame: LiveFrame) async -> [CGPoint] { await LocalRecognition.find(label, in: frame) }
    func focus() -> LiveTarget { LiveTarget(label: field?.label ?? "", isPassword: false, pid: 42, element: focusedElement()) }
    func focusedElement() -> ElementRef? { field.flatMap(element) }
    func display() -> CGRect { screen.bounds }
    private var app: String { screen.scene == .browser ? "com.apple.Safari" : "org.example.benchmark" }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, app) }
    func bundleID(pid: Int32) -> String? { app }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var ownsKeyboard: Bool { false }
    var secureInput: Bool { false }
    func text(of field: ElementRef) -> String? { field == focusedElement() ? page.map { $0.value + screen.pending } : nil }
    func apps() -> [String] { screen.scene == .browser ? ["Safari"] : [] }
    /// Safari is in front already. No other app is there.
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {
        guard screen.scene == .browser, name.lowercased() == "safari" else { throw Rejection.invalid }
        try commit {}
    }
}

extension PlanSocketCheck {
    /// The diagnostic runs in a separate process with exactly one command socket.
    private final class ReportedSpeeds: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ speed: String) { lock.withLock { values.append(speed) } }
        var reported: [String] { lock.withLock { values } }
    }

    public enum Comparison {
        case liveMode, prompts, challenges, recovery
    }

    @MainActor public static func benchmark(options: LiveOptions, comparison: Comparison = .liveMode) async -> String {
        var lines = [String]()
        // Reverse order on the second pair to reduce systematic cache and order effects.
        let challenges = comparison == .challenges || comparison == .recovery
        let scenes: [BenchmarkScene] = challenges ? [.correction, .ambiguous, .moved] : [.simple]
        let trials = [false, true, true, false].flatMap { variant in scenes.map { ($0, variant) } }
        for (scene, variant) in trials {
            let live = comparison != .liveMode || variant
            let screen = BenchmarkScreen(scene: scene), desktop = BenchmarkDesktop(screen)
            var config = options, turns = 0, ending = "timeout", first = 0, sawResult = false
            config.liveMode = live
            switch comparison {
            case .liveMode: config.promptVariant = .current
            case .prompts, .challenges: config.promptVariant = variant ? .current : .original
            case .recovery: config.promptVariant = variant ? .recovery : .current
            }
            config.maxTurns = challenges ? 6 : 5
            var middleRequested = false, changedAt: Double?, asked = 0, sawMove = false
            let metrics = LivePerformance()
            let speeds = ReportedSpeeds()
            let observer = NotificationCenter.default.addObserver(forName: ServiceSpeed.changed, object: nil, queue: nil) {
                if let speed = $0.object as? String { speeds.append(speed) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let brain = LiveBrain(options: config, key: PlanAccess.reference, frames: screen, desktop: desktop,
                                  sink: screen, log: nil, onEvent: { event in
                if event.kind == .request {
                    turns += 1
                    if event.frameID == 1 {
                        middleRequested = true
                        if scene == .moved { screen.scheduleMove() }
                    }
                    if event.frameID == 3 { sawMove = true }
                    if event.frameID == 2 { sawResult = true }
                }
                if event.kind == .asked { asked += 1 }
                if event.kind == .firstDelta, first == 0 { first = Int(event.ms ?? 0) }
                if [.finished, .answered, .failed, .stopped, .finishedUnverified, .finishedWithoutAction, .asked].contains(event.kind) {
                    ending = String(describing: event.kind)
                }
            }, connect: { try ResponsesSocket(apiKey: PlanAccess.reference) }, performance: metrics)
            brain.start()
            let start = nowMs()
            brain.submit(scene.instruction)
            while nowMs() - start < (challenges ? 25_000 : 20_000), !Task.isCancelled {
                if scene == .correction, middleRequested, changedAt == nil, brain.isTaskOpen {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard brain.isTaskOpen, screen.result.step == 1 else { break }
                    let ticket = brain.gate.advance(held: true)
                    brain.holdForSpeech(ticket: ticket)
                    try? await Task.sleep(for: .milliseconds(350))
                    guard let accepted = brain.gate.advance(from: ticket, accept: true) else { break }
                    changedAt = nowMs()
                    screen.clarify()
                    brain.hearVoice("Actually, the right one instead.", ticket: accepted, original: ticket, enabled: true)
                }
                if !brain.isTaskOpen {
                    guard scene == .ambiguous, ending == "asked", asked == 1, changedAt == nil,
                          screen.result.step == 1, screen.result.errors == 0 else { break }
                    changedAt = nowMs()
                    screen.clarify()
                    ending = "timeout"
                    brain.submit("The right one.")
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = Int(nowMs() - start)
            let firstInput = screen.firstInput.map { String(Int($0 - start)) } ?? "-"
            // A terminal command may precede response.completed. Give the existing drain
            // a chance to report speed outside the measured interval. Never retry for it.
            let deadline = nowMs() + 160
            while !brain.isTaskOpen, speeds.reported.count < turns, nowMs() < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            brain.shutdown()
            let requested = ServiceSpeed.reported(config.tier), returned = speeds.reported
            let tiers = returned.isEmpty ? "Unreported" : returned.joined(separator: ",")
            let mismatch = returned.contains { $0 != "Unreported" && $0 != requested }
            let complete = returned.count == turns && !returned.contains("Unreported") && turns > 0
            let status = mismatch ? "mismatch" : complete ? "matched" : "incomplete"
            let recovered = scene == .simple || (scene == .moved ? sawMove : changedAt != nil)
            let recovery = changedAt.flatMap { time in screen.secondInput.map { String(Int($0 - time)) } } ?? "-"
            let ok = recovered && sawResult && screen.result.step == 2 && screen.result.errors == 0 && ["finished", "answered"].contains(ending)
            let prompt = config.promptVariant.rawValue
            let detail = challenges ? "scene=\(scene.rawValue) asked=\(asked) moved=\(sawMove) recovery_ms=\(recovery) " : ""
            lines.append(detail + "prompt=\(prompt) model=\(config.model) live=\(live) ok=\(ok) turns=\(turns) "
                         + "first_ms=\(first) first_input_ms=\(firstInput) elapsed_ms=\(elapsed) "
                         + "local=\(metrics.localActions) wrong=\(screen.result.errors) verified_frame=\(sawResult) ending=\(ending) "
                         + "effort=\(config.effort) requested=\(requested) returned=\(tiers) "
                         + "reports=\(returned.count)/\(turns) speed=\(status)")
            if Task.isCancelled || (turns <= 1 && !ok && (!challenges || ending == "failed")) { break }
        }
        return lines.joined(separator: "\n")
    }
}
