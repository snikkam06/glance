import AppKit
import CoreText
import Providers
import SkySteerCore

/// An opt-in test with actual inference but no desktop, permissions, application launch or OS input.
/// The only window is this in-memory diagram. All non-click actions fail.
final class BenchmarkScreen: LiveFrameSource, InputSink, @unchecked Sendable {
    static let bounds = CGRect(x: 0, y: 0, width: 960, height: 600)
    static let labels = ["Next", "Finish", "Complete"]
    static func rect(_ index: Int) -> CGRect {
        CGRect(x: [160, 560, 360][index], y: 248, width: 240, height: 104)
    }

    private let lock = NSLock()
    private var step = 0, wrong = 0
    private var time = nowMs()
    private let images: [LiveFrame]
    init() { images = (0...2).map(Self.render) }
    var result: (step: Int, errors: Int) { lock.withLock { (step, wrong) } }
    var checkedAt: Double { nowMs() }
    var latest: LiveFrame? {
        lock.withLock {
            let frame = images[step]
            return LiveFrame(id: step, jpeg: frame.jpeg, geometry: frame.geometry, capturedAt: time,
                             signature: frame.signature, pixels: frame.pixels, width: frame.width, height: frame.height)
        }
    }

    func perform(_ action: InputAction) throws {
        try lock.withLock {
            guard step < 2, case .click(let p, 1) = action, Self.rect(step).contains(p) else {
                wrong += 1
                throw Rejection.invalid
            }
            step += 1
            time = nowMs()
        }
    }

    static func render(_ index: Int) -> LiveFrame {
        let width = Int(bounds.width), height = Int(bounds.height)
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4 * width,
                            space: color, bitmapInfo: layout)!
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1))
        ctx.fill(bounds)
        let button = rect(index)
        ctx.setFillColor(CGColor(red: 0.1, green: index == 2 ? 0.5 : 0.28, blue: index == 2 ? 0.23 : 0.78, alpha: 1))
        ctx.addPath(CGPath(roundedRect: button, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.fillPath()
        let title = NSAttributedString(string: labels[index], attributes: [
            .font: NSFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: NSColor.white])
        let line = CTLineCreateWithAttributedString(title)
        ctx.textPosition = CGPoint(x: button.midX - CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: button.midY - 12)
        CTLineDraw(line, ctx)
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
    let buttons = (0...2).map { _ in ElementRef(pid: 42, role: "AXButton", object: NSObject()) }
    init(_ screen: BenchmarkScreen) { self.screen = screen }
    func target(at point: CGPoint) -> LiveTarget {
        let step = screen.result.step
        guard BenchmarkScreen.rect(step).contains(point), step < 2 else { return LiveTarget() }
        return LiveTarget(label: BenchmarkScreen.labels[step], isPassword: false, pid: 42, element: buttons[step])
    }
    func locations(of label: String, in frame: LiveFrame) async -> [CGPoint] { await LocalRecognition.find(label, in: frame) }
    func focus() -> LiveTarget { LiveTarget(isPassword: false, pid: 42) }
    func focusedElement() -> ElementRef? { nil }
    func display() -> CGRect { BenchmarkScreen.bounds }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, "org.example.benchmark") }
    func bundleID(pid: Int32) -> String? { "org.example.benchmark" }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var ownsKeyboard: Bool { false }
    var secureInput: Bool { false }
    func text(of field: ElementRef) -> String? { nil }
    func apps() -> [String] { [] }
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws { throw Rejection.invalid }
}

extension PlanSocketCheck {
    @MainActor public static func benchmark(options: LiveOptions) async -> String {
        var lines = [String]()
        // Reverse order on the second pair to reduce systematic cache and order effects.
        for live in [false, true, true, false] {
            let screen = BenchmarkScreen(), desktop = BenchmarkDesktop(screen)
            var config = options, turns = 0, ending = "timeout", first = 0, sawResult = false
            config.liveMode = live
            config.maxTurns = 5
            let metrics = LivePerformance()
            let brain = LiveBrain(options: config, key: PlanAccess.reference, frames: screen, desktop: desktop,
                                  sink: screen, log: nil, onEvent: { event in
                if event.kind == .request {
                    turns += 1
                    if screen.result.step == 2 { sawResult = true }
                }
                if event.kind == .firstDelta, first == 0 { first = Int(event.ms ?? 0) }
                if [.finished, .answered, .failed, .stopped, .finishedUnverified, .finishedWithoutAction, .asked].contains(event.kind) {
                    ending = String(describing: event.kind)
                }
            }, connect: { try ResponsesSocket(apiKey: PlanAccess.reference) }, performance: metrics)
            brain.start()
            let start = nowMs()
            brain.submit("Click Next once. When the Finish button appears, click it once. Confirm when Complete is visible. Use only clicks.")
            while brain.isTaskOpen, nowMs() - start < 20_000 {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = Int(nowMs() - start)
            brain.shutdown()
            let ok = sawResult && screen.result.step == 2 && screen.result.errors == 0 && ["finished", "answered"].contains(ending)
            lines.append("live=\(live) ok=\(ok) turns=\(turns) first_ms=\(first) elapsed_ms=\(elapsed) local=\(metrics.localActions) wrong=\(screen.result.errors) verified_frame=\(sawResult) ending=\(ending)")
            if turns <= 1 && !ok { break }
        }
        return lines.joined(separator: "\n")
    }
}
