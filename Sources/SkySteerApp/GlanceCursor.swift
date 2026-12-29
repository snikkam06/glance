import AppKit
import SkySteerCore
import SwiftUI

/// Positions are global Quartz points. The tip stays fixed during squash and blink.
struct GlanceMotion {
    static let minimumVisibility: TimeInterval = 0.5

    struct Frame {
        var tip: CGPoint
        var gaze = CGPoint.zero
        var eyelid = 1.0
        var breath = 0.0
        var squash = 0.0
        var ripple: Double?
        var opacity = 1.0
        var scale = 1.0
        var tilt = 0.0
    }

    private var start: CGPoint
    private var end: CGPoint
    private var began: Double
    private var duration = 0.0
    private var visibleUntil = 0.0
    private var pressed: Double?
    private var dragging = false
    private var pointing = false
    private var pendingReturn: (home: CGPoint, time: Double)?
    private var returning = false
    private var paused = false
    let reduced: Bool

    init(home: CGPoint, now: Double, reduced: Bool) {
        start = home
        end = home
        began = now
        self.reduced = reduced
    }

    /// Display-only guidance. Fly from the capsule, linger beside the target,
    /// then return. A tracked scroll updates the destination without replaying the flight.
    mutating func point(at target: CGPoint, home: CGPoint, now: Double) {
        if pointing {
            if now < visibleUntil { end = target }
            return
        }
        self = GlanceMotion(home: home, now: now, reduced: reduced)
        pointing = true
        end = target
        duration = reduced ? 0 : min(max(hypot(end.x - start.x, end.y - start.y) / 2000, 0.28), 0.68)
        visibleUntil = now + duration + 3
        pendingReturn = (home, visibleUntil)
    }

    /// Clicky's companion sits 35 points across and 25 down from the pointer.
    /// Reverse the offset at the edges so the user's cursor remains unobstructed.
    static func companion(at mouse: CGPoint, screen: CGRect) -> CGPoint? {
        guard screen.contains(mouse) else { return nil }
        let x = mouse.x - screen.minX, y = screen.maxY - mouse.y
        return CGPoint(x: x + (x > screen.width - 70 ? -35 : 35),
                       y: y + (y > screen.height - 60 ? -25 : 25))
    }

    mutating func post(_ action: InputAction, now: Double) {
        let point: CGPoint
        var click = false, tracking = false
        switch action {
        case .click(let p, _), .rightClick(let p): point = p; click = true
        case .dragDown(let p): point = p; dragging = true; tracking = true
        case .dragMove(let p): point = p; dragging = true; tracking = true
        case .dragUp(let p): point = p; dragging = false; tracking = true
        case .move(let p), .scroll(let p, _): point = p
        case .key, .text: return
        }
        pendingReturn = nil
        pointing = false
        if !tracking { dragging = false }
        // Repeated input at the same target renews the hold without restarting travel.
        defer { visibleUntil = max(now, began + duration) + Self.minimumVisibility }
        if !tracking && point == end && !returning && !paused {
            if click { pressed = max(now, began + duration) }
            return
        }
        start = frame(at: now)?.tip ?? point
        end = point
        paused = false
        returning = false
        began = now
        duration = tracking || reduced ? 0 : min(0.145, hypot(end.x - start.x, end.y - start.y) / 5000)
        pressed = click ? now + duration : nil
    }

    mutating func finish(home: CGPoint, pause: Bool, now: Double) {
        guard !returning && !paused else { return }
        // Even a move or scroll can finish before the first display refresh.
        // Hold the target briefly without delaying input or task completion.
        if !pause, now < visibleUntil {
            pendingReturn = (home, visibleUntil)
            return
        }
        pendingReturn = nil
        start = frame(at: now)?.tip ?? end
        end = pause ? start : home
        began = now
        duration = reduced ? 0 : (pause ? 0.38 : 0.29)
        paused = pause
        returning = !pause
        dragging = false
        pressed = nil
    }

    // Adapted from Farza's Clicky, OverlayWindow.swift (e71105ce), MIT.
    // See Support/Assets/Clicky-LICENSE.txt. Sample the flight by elapsed time so
    // a missed refresh never delays arrival or affects the real input path.
    private func arc(_ progress: Double) -> Frame {
        if progress >= 1 { return Frame(tip: end) }
        let dx = end.x - start.x, dy = end.y - start.y
        let arcHeight = min(hypot(dx, dy) * 0.2, 80)
        let control = CGPoint(x: (start.x + end.x) / 2, y: max(0, (start.y + end.y) / 2 - arcHeight))
        let t = progress * progress * (3 - 2 * progress)
        let u = 1 - t
        let tip = CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                          y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
        let tangentX = 2 * u * (control.x - start.x) + 2 * t * (end.x - control.x)
        let tangentY = 2 * u * (control.y - start.y) + 2 * t * (end.y - control.y)
        let length = max(1, hypot(tangentX, tangentY))
        let pulse = sin(progress * .pi)
        var pose = Frame(tip: tip)
        pose.gaze = CGPoint(x: tangentX / length * 2, y: tangentY / length * 2)
        pose.tilt = 18 * tangentX / length * pulse
        pose.scale = 1 + 0.18 * pulse
        return pose
    }

    func frame(at now: Double) -> Frame? {
        if let pending = pendingReturn, now >= pending.time {
            var flight = self
            flight.pendingReturn = nil
            flight.finish(home: pending.home, pause: false, now: pending.time)
            return flight.frame(at: now)
        }
        let elapsed = max(0, now - began)
        let t = duration > 0 ? min(1, elapsed / duration) : 1
        if (paused || returning) && t >= 1 { return nil }
        let dx = end.x - start.x, dy = end.y - start.y
        let progress = 1 - pow(1 - t, 3)
        var result = pointing && !paused ? arc(t) : Frame(tip: CGPoint(x: start.x + dx * progress, y: start.y + dy * progress))
        if paused {
            result.eyelid = 0.16
            result.opacity = 1 - t * t
            return result
        }
        if returning {
            result.opacity = 1 - t * t
            result.scale *= 1 - 0.82 * t
        }
        if dragging { result.eyelid = 0.48 }
        guard !reduced else { return result }
        if t < 1 {
            if pointing { return result }
            let distance = max(1, hypot(dx, dy))
            result.gaze = CGPoint(x: dx / distance * 2, y: dy / distance * 2)
        } else if !dragging {
            result.breath = (1 - cos(elapsed * 2.6)) / 2
            let blink = abs(elapsed.truncatingRemainder(dividingBy: 4.1) - 3.8)
            result.eyelid = max(0.16, min(1, blink / 0.085))
        }
        if let pressed, now >= pressed && now < pressed + 0.34 {
            let age = now - pressed
            result.ripple = age / 0.34
            result.squash = sin(.pi * min(1, age / 0.16))
        }
        return result
    }
}

struct GlanceGlyph: View {
    let pose: GlanceMotion.Frame
    let palette: VisiPalette
    var flipX = false
    var flipY = false
    static let inset = 40.0
    static let side = 2 * inset

    private var silhouette: Path {
        Path { p in
            p.move(to: .zero)
            p.addCurve(to: CGPoint(x: 4, y: 1), control1: CGPoint(x: 0.8, y: -0.5), control2: CGPoint(x: 2, y: 0))
            p.addLine(to: CGPoint(x: 28, y: 12))
            p.addCurve(to: CGPoint(x: 27, y: 20), control1: CGPoint(x: 33, y: 14), control2: CGPoint(x: 32, y: 19))
            p.addCurve(to: CGPoint(x: 16, y: 29), control1: CGPoint(x: 21, y: 21), control2: CGPoint(x: 19, y: 24))
            p.addCurve(to: CGPoint(x: 8, y: 28), control1: CGPoint(x: 13, y: 34), control2: CGPoint(x: 9, y: 33))
            p.addLine(to: CGPoint(x: 0, y: 3))
            p.closeSubpath()
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let t = pose.ripple {
                let radius = 5 + t * 23
                Circle().stroke(palette.last, lineWidth: 2.5 - t)
                    .frame(width: radius * 2, height: radius * 2)
                    .opacity(1 - t).offset(x: -radius, y: -radius)
            }
            ZStack(alignment: .topLeading) {
                silhouette.fill(LinearGradient(colors: [
                    Color(red: 0.12, green: 0.82, blue: 1), palette.first, palette.last,
                    Color(red: 0.79, green: 0.63, blue: 1)
                ], startPoint: .topLeading, endPoint: UnitPoint(x: 0.78, y: 0.8 - 0.19 * pose.breath)))
                silhouette.stroke(.white.opacity(0.95), lineWidth: 1.3)
                HStack(spacing: 3.5) {
                    ForEach(0..<2) { _ in Capsule().fill(.white).frame(width: 3.4, height: 7 * pose.eyelid) }
                }
                .shadow(color: .white.opacity(0.55), radius: 2)
                .position(x: 15 + (flipX ? -pose.gaze.x : pose.gaze.x),
                          y: 15 + (flipY ? -pose.gaze.y : pose.gaze.y))
            }
            .frame(width: 32, height: 32)
            .scaleEffect(x: pose.scale * (1 + 0.1 * pose.squash), y: pose.scale * (1 - 0.2 * pose.squash), anchor: .topLeading)
            .rotationEffect(.degrees(pose.tilt), anchor: .topLeading)
            .scaleEffect(x: flipX ? -1 : 1, y: flipY ? -1 : 1, anchor: .topLeading)
            .shadow(color: .black.opacity(0.34), radius: 2, y: 1.5)
        }
        .frame(width: Self.side, height: Self.side, alignment: .topLeading)
        .offset(x: Self.inset, y: Self.inset)
        .opacity(pose.opacity)
        .accessibilityHidden(true)
    }
}

@MainActor final class GlanceCursor {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private var motion: GlanceMotion?
    private var timer: Timer?
    private var following = false
    private var hiddenByUser = false
    private var lastMouseTarget: CGPoint?
    private var guideTip: (point: CGPoint, flipX: Bool, flipY: Bool)?
    private var lastDraw = -Double.infinity
    private let colors: VisiColors
    private let panel: NSPanel
    private let host: NSHostingView<GlanceGlyph>
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(colors: VisiColors, window: NSPanel? = nil) {
        self.colors = colors
        let size = CGSize(width: GlanceGlyph.side, height: GlanceGlyph.side)
        panel = window ?? Panel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.setAccessibilityElement(false)
        CapturePrivacy.apply(to: panel)
        host = NSHostingView(rootView: GlanceGlyph(pose: .init(tip: .zero), palette: .calm))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    deinit { timer?.invalidate() }

    func followMouse(_ enabled: Bool) {
        guard enabled != following else { return }
        hide()
        guard enabled else { return }
        following = true
        draw()
        startTimer()
    }

    func point(at target: CGPoint, home: CGPoint, first: Bool) {
        // The locator stays on the exact pixel. Keep the glyph just outside it,
        // facing inward at an edge, as in Clicky's startNavigatingToElement.
        guard let screen = NSScreen.screens.first else { return }
        let flipX = target.x + 8 > screen.frame.width - GlanceGlyph.inset
        let flipY = target.y + 12 > screen.frame.height - GlanceGlyph.inset
        let tip = CGPoint(x: target.x + (flipX ? -8 : 8), y: target.y + (flipY ? -12 : 12))
        if first {
            followMouse(false)
            motion = GlanceMotion(home: home, now: now, reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        guard motion != nil else { return }
        guideTip = (tip, flipX, flipY)
        motion?.point(at: tip, home: home, now: now)
        draw()
        startTimer()
    }

    func post(_ action: InputAction, home: CGPoint) {
        followMouse(false)
        guideTip = nil
        if motion == nil {
            motion = GlanceMotion(home: home, now: now, reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        motion?.post(action, now: now)
        draw()
        if motion?.reduced == true {
            timer?.invalidate()
            timer = nil
        } else { startTimer() }
    }

    private func startTimer() {
        guard timer == nil, motion != nil || following else { return }
        let tick = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.draw(tick: true) }
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    func finish(home: CGPoint, pause: Bool) {
        if following { return hide() }
        motion?.finish(home: home, pause: pause, now: now)
        draw()
        // A still cursor has no animation timer. Its brief hold also needs to expire.
        startTimer()
    }

    func hide() {
        guard motion != nil || timer != nil || following else { return }
        following = false
        guideTip = nil
        lastMouseTarget = nil
        timer?.invalidate()
        timer = nil
        motion = nil
        panel.orderOut(nil)
    }

    /// Hides or restores the pointer without discarding its current flight or follow state.
    func setHidden(_ hidden: Bool, restoreMotion: Bool = true) {
        guard hiddenByUser != hidden else { return }
        hiddenByUser = hidden
        if hidden { panel.orderOut(nil) }
        else if restoreMotion { draw() }
        else { hide() }
    }

    private func draw(tick: Bool = false) {
        guard !hiddenByUser else { return }
        let time = now
        var moved = false
        guard let screen = NSScreen.screens.first else { return hide() }
        if following {
            guard let target = GlanceMotion.companion(at: NSEvent.mouseLocation, screen: screen.frame) else {
                if lastMouseTarget != nil { panel.orderOut(nil) }
                lastMouseTarget = nil
                motion = nil
                return
            }
            if motion == nil {
                motion = GlanceMotion(home: target, now: time, reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            if lastMouseTarget != target {
                moved = true
                lastMouseTarget = target
                motion?.post(.move(target), now: time)
            } else if motion?.reduced == true { return }
        }
        guard let pose = motion?.frame(at: time) else { return hide() }
        if tick, !moved, pose.gaze == .zero, pose.ripple == nil, pose.opacity == 1, pose.eyelid == 1,
           time - lastDraw < 1 / 15 { return }
        lastDraw = time
        let origin = CGPoint(x: pose.tip.x - GlanceGlyph.inset,
                             y: screen.frame.maxY - pose.tip.y + GlanceGlyph.inset - GlanceGlyph.side)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        // Keep the tip and click ripple at the posted point. Only the body faces inward.
        let settled = guideTip?.point == pose.tip ? guideTip : nil
        host.rootView = GlanceGlyph(pose: pose, palette: colors.palette,
                                    flipX: settled?.flipX ?? (pose.tip.x > screen.frame.width - GlanceGlyph.inset),
                                    flipY: settled?.flipY ?? (pose.tip.y > screen.frame.height - GlanceGlyph.inset))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
