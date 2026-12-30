import AppKit
import SwiftUI
import WebKit
import SkySteerCore

/// The complete set of values that can cross into the local renderer.
struct VisiState: Equatable {
    enum Activity: String { case resting, listening, thinking, working, typing, speaking }
    typealias Expression = AvatarCue.Expression
    typealias Gesture = AvatarCue.Gesture

    struct Preview: Equatable {
        let id = UUID()
        var feeling: Expression?
        var gesture: Gesture?
    }

    let activity: Activity
    let expression: Expression
    let level: Double
    let still: Bool
    var target: CGPoint
    let preview: Preview?
    var reaction: VisiBehavior.Reaction?
    var mood = 0.0
    var speaking = false
    /// Visi is a ghost while Glance is hidden from screen capture.
    var ghost = false

    init(_ activity: Activity, level: Double = 0, expression: Expression = .calm,
         still: Bool = false, target: CGPoint = .zero, preview: Preview? = nil) {
        self.activity = activity
        self.expression = expression
        self.level = activity == .listening && level.isFinite && !still ? min(1, max(0, (level - 0.012) / 0.12)) : 0
        self.still = still
        self.target = still ? .zero : target
        self.preview = preview
    }

    var payload: [String: Any] {
        let motion: Activity = preview == nil ? activity : preview?.gesture == nil ? .resting : .speaking
        let cue = preview == nil && !still ? reaction : nil
        return ["activity": motion.rawValue, "expression": (preview?.feeling ?? cue?.expression ?? expression).rawValue,
                "level": level, "still": still, "x": target.x, "y": target.y, "mood": mood,
                "speaking": speaking, "ghost": ghost, "preview": preview != nil,
                "accent": (preview?.gesture ?? cue?.gesture)?.rawValue ?? "",
                "turn": preview?.id.uuidString ?? cue.map { String($0.began) } ?? ""]
    }
}

struct VisiAvatar: View {
    let activity: VisiState.Activity
    let size: CGFloat
    var level: Double = 0
    var animate = true
    var expression: VisiState.Expression = .calm
    var preview: VisiState.Preview?
    var behavior: VisiBehavior?
    var speaking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(CompatibilitySettings.screenCaptureKey) private var ghost = false
    @State private var gaze = CGPoint.zero

    var body: some View {
        var state = VisiState(activity, level: level, expression: expression,
                              still: !animate || reduceMotion, target: gaze, preview: preview)
        state.ghost = ghost
        return VisiCanvas(state: state, behavior: behavior, speaking: speaking)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        gaze = CGPoint(x: 2 * point.x / size - 1, y: 1 - 2 * point.y / size)
                    case .ended: gaze = .zero
                    }
                }
            }
    }

    /// The face, or the ghost, remains legible as a monochrome template in the menu bar.
    static func menuBarImage(side: CGFloat = 18, ghost asGhost: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: rect.width / 18, y: rect.height / 18)
            context.setFillColor(NSColor.black.cgColor)
            if asGhost {
                // A round crown, straight sides and a hem of three scallops.
                let ghost = CGMutablePath()
                ghost.move(to: CGPoint(x: 2, y: 15.5))
                ghost.addLine(to: CGPoint(x: 2, y: 8))
                ghost.addArc(center: CGPoint(x: 9, y: 8), radius: 7, startAngle: .pi, endAngle: 0, clockwise: false)
                ghost.addLine(to: CGPoint(x: 16, y: 15.5))
                for x in [16, 16 - 14.0 / 3, 16 - 28.0 / 3] {
                    ghost.addQuadCurve(to: CGPoint(x: x - 14.0 / 3, y: 15.5), control: CGPoint(x: x - 7.0 / 3, y: 19))
                }
                ghost.closeSubpath()
                context.addPath(ghost)
            } else {
                context.addPath(CGPath(roundedRect: CGRect(x: 2, y: 1, width: 14, height: 16),
                                       cornerWidth: 6, cornerHeight: 6, transform: nil))
            }
            for x in [5, 10] {
                context.addPath(CGPath(roundedRect: CGRect(x: x, y: asGhost ? 6 : 5, width: 3, height: asGhost ? 4 : 7),
                                       cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            }
            context.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Glance"
        return image
    }
}

private struct VisiCanvas: NSViewRepresentable {
    @Environment(\.visiColors) private var colors
    let state: VisiState
    let behavior: VisiBehavior?
    let speaking: Bool

    func makeNSView(context: Context) -> VisiWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = VisiWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = view
        return view
    }

    func updateNSView(_ view: VisiWebView, context: Context) {
        view.colors = colors
        view.present(state, behavior: behavior, speaking: speaking)
    }
}

/// Keep the canvas passive. The enclosing native button owns clicks and keyboard focus.
private final class VisiWebView: WKWebView, WKNavigationDelegate {
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let html: String? = {
        var url = Bundle.main.url(forResource: "Visi", withExtension: "html")
        #if DEBUG
        if url == nil {
            url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Support/Assets/Visi.html")
        }
        #endif
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }()

    weak var colors: VisiColors? {
        didSet { if oldValue !== colors { updateSampling() } }
    }
    private var sampling: Task<Void, Never>?
    private var samplingFrame = false

    private func updateSampling() {
        guard window != nil, colors != nil else {
            sampling?.cancel()
            sampling = nil
            return
        }
        guard sampling == nil else { return }
        sampling = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                self?.sample()
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
        }
    }

    private func sample() {
        guard ready, !samplingFrame, window?.occlusionState.contains(.visible) == true else { return }
        samplingFrame = true
        callAsyncJavaScript("return await window.visiPalette()", arguments: [:], in: nil, in: .page) {
            [weak self] result in
            self?.samplingFrame = false
            if case .success(let value) = result, let rgb = value as? [Int] { self?.colors?.accept(rgb) }
        }
    }

    private var started = false
    private var ready = false
    private var sending = false
    private var latest: VisiState?
    private var base: VisiState?
    private var behavior: VisiBehavior?
    private var tracking: Task<Void, Never>?
    private var cursor: CGPoint?
    private var followUntil = 0.0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSampling()
        updateTracking()
        guard window != nil, !started, let html = Self.html else { return }
        started = true
        loadHTMLString(html, baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        sendLatest()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        started = false
        if window != nil, let html = Self.html {
            started = true
            loadHTMLString(html, baseURL: nil)
        }
    }

    func present(_ state: VisiState, behavior: VisiBehavior?, speaking: Bool) {
        base = state
        base?.speaking = speaking
        self.behavior = behavior
        updateTracking()
        refresh()
    }

    private func updateTracking() {
        guard window != nil, behavior != nil, base?.still == false else {
            tracking?.cancel()
            tracking = nil
            cursor = nil
            followUntil = 0
            return
        }
        guard tracking == nil else { return }
        tracking = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                self?.refresh()
            }
        }
    }

    private func refresh() {
        guard var frame = base else { return }
        if let behavior, !frame.still, frame.preview == nil, let window {
            let now = ProcessInfo.processInfo.systemUptime
            if let reaction = behavior.reaction, reaction.until > now { frame.reaction = reaction }
            frame.mood = (behavior.mood(at: now) * 20).rounded() / 20
            let point = NSEvent.mouseLocation
            if let cursor, cursor != point { followUntil = now + 1.4 }
            cursor = point
            let center = window.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil))
            if frame.speaking {
                frame.target = .zero
            } else if let focus = behavior.focus(at: now), let main = NSScreen.screens.first {
                frame.target = VisiBehavior.direction(from: center, to: CGPoint(x: focus.x, y: main.frame.maxY - focus.y))
            } else if now < followUntil, frame.target == .zero {
                frame.target = VisiBehavior.direction(from: center, to: point)
            }
        }
        guard frame != latest else { return }
        latest = frame
        sendLatest()
    }

    private func sendLatest() {
        guard ready, !sending, let state = latest else { return }
        sending = true
        callAsyncJavaScript("window.updateAvatar(state)", arguments: ["state": state.payload], in: nil, in: .page) {
            [weak self] _ in
            guard let self else { return }
            self.sending = false
            if self.latest != state { self.sendLatest() }
        }
    }
}

struct VisiPreviewMenu: View {
    @Binding var preview: VisiState.Preview?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Menu("Preview Expression") {
            ForEach(VisiState.Expression.allCases, id: \.self) { feeling in
                Button(feeling.rawValue.capitalized) { preview = .init(feeling: feeling) }
            }
        }
        Menu("Preview Gesture") {
            ForEach(VisiState.Gesture.allCases, id: \.self) { gesture in
                Button(gesture.rawValue.replacingOccurrences(of: "-", with: " ").capitalized) {
                    preview = .init(gesture: gesture)
                }
            }
        }
        .disabled(reduceMotion)
    }
}

extension View {
    func expireVisiPreview(_ preview: Binding<VisiState.Preview?>) -> some View {
        task(id: preview.wrappedValue?.id) {
            guard preview.wrappedValue != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            preview.wrappedValue = nil
        }
    }
}
