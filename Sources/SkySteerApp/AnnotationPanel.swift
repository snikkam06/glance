import AppKit
import LiveBrain
import SwiftUI

/// All geometry, including label placement, is in main-display points from the top left.
enum AnnotationLayout {
    static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)

    static func bounds(_ mark: ScreenMark) -> CGRect {
        if mark.kind == .point {
            return CGRect(origin: mark.start, size: .zero).insetBy(dx: -16, dy: -16)
        }
        let box = CGRect(x: mark.start.x, y: mark.start.y, width: mark.end.x - mark.start.x,
                      height: mark.end.y - mark.start.y).standardized
        return mark.via.reduce(box) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Prefer the arrow's tail for a caption, leaving the tip free for the pointer.
    /// Try all four sides before allowing a caption inside a large highlighted area.
    static func captions(_ marks: [ScreenMark], visible: CGRect) -> [CGRect?] {
        let area = visible.insetBy(dx: 8, dy: 8)
        let targets = marks.map { bounds($0).insetBy(dx: -4, dy: -4) }
        var placed: [CGRect] = []
        return marks.map { mark in
            guard !mark.label.isEmpty, area.width > 40, area.height >= 26 else { return nil }
            let width = min(240, area.width, ceil((mark.label as NSString).size(withAttributes: [.font: font]).width) + 22)
            let height: CGFloat = 26
            let box = mark.kind == .arrow ? CGRect(origin: mark.start, size: .zero) : bounds(mark)
            let x = box.midX - width / 2, y = box.midY - height / 2
            let origins = [
                CGPoint(x: x, y: box.minY - 10 - height), CGPoint(x: x, y: box.maxY + 10),
                CGPoint(x: box.minX - 10 - width, y: y), CGPoint(x: box.maxX + 10, y: y),
            ]
            var fallback: CGRect?
            for origin in origins {
                let frame = CGRect(x: min(max(area.minX, origin.x), area.maxX - width),
                                   y: min(max(area.minY, origin.y), area.maxY - height), width: width, height: height)
                guard !placed.contains(where: { $0.intersects(frame) }) else { continue }
                if !targets.contains(where: { $0.intersects(frame) }) {
                    fallback = frame
                    break
                }
                if fallback == nil { fallback = frame }
            }
            if let fallback { placed.append(fallback.insetBy(dx: -4, dy: -4)) }
            return fallback
        }
    }

    /// The wings scale down on very short arrows. Keep the tip on the exact target.
    static func stroke(_ mark: ScreenMark, in box: CGRect) -> Path {
        switch mark.kind {
        case .point, .ring: return Path(ellipseIn: box)
        case .highlight: return Path(roundedRect: box, cornerRadius: min(8, box.width / 4, box.height / 4))
        case .line, .arrow, .path:
            var path = Path()
            path.move(to: mark.start)
            for vertex in mark.via { path.addLine(to: vertex) }
            path.addLine(to: mark.end)
            let dx = mark.end.x - mark.start.x, dy = mark.end.y - mark.start.y
            let length = hypot(dx, dy)
            if mark.kind == .arrow, length > 0 {
                let scale = min(0.35, 14 / length)
                let x = dx * scale, y = dy * scale
                path.move(to: CGPoint(x: mark.end.x - x + 0.56 * y, y: mark.end.y - y - 0.56 * x))
                path.addLine(to: mark.end)
                path.addLine(to: CGPoint(x: mark.end.x - x - 0.56 * y, y: mark.end.y - y + 0.56 * x))
            }
            return path
        }
    }
}

private struct AnnotationStroke: View {
    let mark: ScreenMark
    let caption: CGRect?
    let reduceMotion: Bool
    @State private var drawn = false

    var body: some View {
        let box = AnnotationLayout.bounds(mark)
        let path = AnnotationLayout.stroke(mark, in: box)
        let warm = mark.kind == .highlight
        let colors = warm ? [Color(red: 1, green: 0.8, blue: 0.05), .orange]
                          : [Color(red: 0, green: 0.74, blue: 1), Color(red: 0.36, green: 0.27, blue: 1)]
        let ink = LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
        let progress: CGFloat = drawn || reduceMotion ? 1 : 0
        let outline = path.trim(from: 0, to: progress)
        ZStack(alignment: .topLeading) {
            if warm { path.fill(Color.yellow.opacity(0.26 * progress)) }
            // A light keyline on dark screens, saturated ink over light ones.
            outline.stroke(.white.opacity(0.94), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            outline.stroke(ink, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
            if let caption {
                Text(verbatim: mark.label)
                    .font(Font(AnnotationLayout.font))
                    .lineLimit(1)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(width: caption.width, height: caption.height)
                    .background(Color(red: 0.07, green: 0.09, blue: 0.16).opacity(0.96), in: Capsule())
                    .overlay(Capsule().strokeBorder(ink, lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
                    .position(x: caption.midX, y: caption.midY)
                    .opacity(progress)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.26)) { drawn = true }
        }
    }
}

struct AnnotationCanvas: View {
    let marks: [ScreenMark]
    let visible: CGRect
    let reduceMotion: Bool

    var body: some View {
        let captions = AnnotationLayout.captions(marks, visible: visible)
        ZStack(alignment: .topLeading) {
            ForEach(marks.indices, id: \.self) { index in
                // Tracking changes coordinates in place, preserving each stroke's reveal.
                AnnotationStroke(mark: marks[index], caption: captions[index], reduceMotion: reduceMotion)
                    .id(marks[index].kind)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor final class AnnotationPanel {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private let panel: NSPanel
    private var host: NSHostingView<AnnotationCanvas>?
    private var marks: [ScreenMark] = []
    private var hiddenByUser = false

    init(window: NSPanel? = nil) {
        panel = window ?? Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.setAccessibilityElement(false)
        CapturePrivacy.apply(to: panel)
    }

    func show(_ marks: [ScreenMark]) {
        guard !marks.isEmpty, let screen = NSScreen.screens.first else { return hide() }
        self.marks = marks
        let frame = screen.frame
        let visible = screen.visibleFrame
        let safeArea = CGRect(x: visible.minX - frame.minX, y: frame.maxY - visible.maxY,
                              width: visible.width, height: visible.height)
        let canvas = AnnotationCanvas(marks: marks, visible: safeArea,
                                      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        if let host {
            host.rootView = canvas
        } else {
            let host = NSHostingView(rootView: canvas)
            host.sizingOptions = []
            host.frame = CGRect(origin: .zero, size: frame.size)
            host.autoresizingMask = [.width, .height]
            panel.contentView = host
            self.host = host
        }
        if !hiddenByUser { panel.orderFrontRegardless() }
    }

    func hide() {
        guard host != nil else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        host = nil
        marks = []
    }

    /// Hides or restores the drawings while keeping them for when the overlays return.
    func setHidden(_ hidden: Bool) {
        guard hiddenByUser != hidden else { return }
        hiddenByUser = hidden
        if hidden { panel.orderOut(nil) }
        else if host != nil { panel.orderFrontRegardless() }
    }
}
