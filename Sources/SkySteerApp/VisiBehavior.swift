import Foundation
import SkySteerCore

/// Session-local visual feedback. No screen text, transcript or action history.
struct VisiBehavior: Equatable {
    typealias Expression = AvatarCue.Expression
    typealias Gesture = AvatarCue.Gesture

    struct Reaction: Equatable {
        let expression: Expression
        let gesture: Gesture?
        let began: TimeInterval
        let until: TimeInterval
        let suggested: Bool
    }

    private(set) var reaction: Reaction?
    private(set) var confidence = 0.0
    private var lastChange = 0.0
    private var actions = 0
    private var setbacks = 0
    private var recovering = false
    private var fieldTurn: Int?
    private var target: CGPoint?
    private var targetUntil = 0.0
    private var lastGesture: Gesture?
    private var lastAction = -Double.infinity

    mutating func apply(_ event: LabEvent, after hud: HUDState, now: TimeInterval) {
        guard event.run >= hud.run, event.run != hud.run || hud.phase != .paused else { return }
        if event.kind == .avatar && (!hud.isActive || event.run != hud.run) { return }
        if event.reason == .superseded { return }
        if event.run > hud.run {
            target = nil
            fieldTurn = nil
            reaction = nil
            actions = 0
        }
        switch event.kind {
        case .instruction:
            let correction = [.checking, .planning, .blocked].contains(hud.phase)
            react(correction ? .startled : .warm, correction ? [.reverse, .take] : [.softNod, .upNod], now)
        case .avatar:
            if let cue = event.cue {
                react(cue.expression, cue.gesture.map { [$0] } ?? [], now, duration: 1.65, suggested: true)
            } else if let point = event.point, event.turn == fieldTurn {
                look(at: point, now)
            }
        case .command:
            fieldTurn = event.verb == "type" ? event.turn : nil
            if let point = event.point { look(at: point, now) }
            else if event.verb == "open_app" { target = nil }
            if event.verb == "wait" || event.verb == "open_app" {
                react(.calm, [.glance, .lookAway], now)
            } else if now - lastAction > 2.4 {
                react(event.verb == "type" ? .neutral : .curious, [.eyeLead, .leanIn, .smallBeat], now)
            }
            lastAction = now
        case .posted:
            guard event.verb != "wait" else { return }
            actions += 1
            adjust(0.035, now)
            if recovering {
                recovering = false
                react(.warm, [.softNod, .upNod], now)
            }
        case .request:
            fieldTurn = nil
        case .rejected, .failed, .finishedUnverified:
            fieldTurn = nil
            target = nil
            setbacks += 1
            recovering = true
            adjust(-0.34, now)
            reaction = nil
            react(event.kind == .failed ? .deflated : setbacks > 1 ? .unsure : .startled,
                  setbacks > 1 ? [.tilt, .shake] : [.take, .reverse], now, duration: 1.35)
        case .finished, .answered:
            fieldTurn = nil
            target = nil
            if let point = event.point { look(at: point, now, duration: 3) }
            adjust(0.3, now)
            let difficult = actions >= 4 || setbacks > 0
            react(difficult ? .delighted : .warm, difficult ? [.bodyLift, .upNod] : [.softNod, .smallBeat], now)
            recovering = false
            setbacks = 0
        case .asked:
            target = nil
            react(.curious, [.tilt, .leanIn], now)
        case .stopped:
            self = Self()
        default: break
        }
    }

    mutating func listen(interrupting: Bool, now: TimeInterval) {
        target = nil
        fieldTurn = nil
        reaction = nil
        react(interrupting ? .startled : .warm, interrupting ? [.take, .eyeLead] : [.leanIn, .tilt], now)
    }

    private mutating func react(_ expression: Expression, _ choices: [Gesture], _ now: TimeInterval,
                                duration: Double = 1, suggested: Bool = false) {
        if !suggested, let reaction, now < reaction.until,
           reaction.suggested || now - reaction.began < 0.55 { return }
        let gesture = choices.filter { $0 != lastGesture }.randomElement()
        if let gesture { lastGesture = gesture }
        reaction = Reaction(expression: expression, gesture: gesture, began: now, until: now + duration, suggested: suggested)
    }

    private mutating func adjust(_ delta: Double, _ now: TimeInterval) {
        confidence = min(1, max(-1, mood(at: now) + delta))
        lastChange = now
    }

    func mood(at now: TimeInterval) -> Double {
        confidence * exp(-max(0, now - lastChange) / 24)
    }

    private mutating func look(at point: CGPoint, _ now: TimeInterval, duration: Double = 1.65) {
        target = point
        targetUntil = now + duration
    }

    func focus(at now: TimeInterval) -> CGPoint? { now < targetUntil ? target : nil }

    /// Convert AppKit screen points to a bounded direction. Preserve the angle on large displays.
    static func direction(from origin: CGPoint, to point: CGPoint) -> CGPoint {
        let dx = point.x - origin.x, dy = point.y - origin.y
        guard dx.isFinite, dy.isFinite else { return .zero }
        let scale = 0.78 / max(150, abs(dx), abs(dy))
        return CGPoint(x: dx * scale, y: dy * scale)
    }
}
