import XCTest
import SkySteerCore
@testable import SkySteerApp

final class VisiBehaviorTests: XCTestCase {
    func testRecoveryAndMoodCarryAcrossActionsAndFade() {
        var behavior = VisiBehavior(), hud = HUDState()
        func send(_ kind: LabEvent.Kind, _ time: Double) {
            let event = LabEvent(kind, run: 1, verb: "click", reason: kind == .rejected ? .staleTarget : nil)
            behavior.apply(event, after: hud, now: time)
            hud.apply(event)
        }
        send(.instruction, 1)
        send(.rejected, 2)
        XCTAssertEqual(behavior.reaction?.expression, .startled)
        send(.rejected, 3)
        XCTAssertEqual(behavior.reaction?.expression, .unsure)
        XCTAssertLessThan(behavior.confidence, -0.5)
        send(.posted, 4)
        XCTAssertEqual(behavior.reaction?.expression, .warm)
        send(.finished, 5)
        XCTAssertEqual(behavior.reaction?.expression, .delighted)
        XCTAssertLessThan(abs(behavior.mood(at: 75)), abs(behavior.confidence))
        send(.stopped, 6)
        XCTAssertEqual(behavior, VisiBehavior())
    }

    func testGazeAndCorrectionsIgnoreStaleEvents() {
        var behavior = VisiBehavior(), hud = HUDState()
        let point = CGPoint(x: 700, y: 320)
        hud.apply(LabEvent(.instruction, run: 2))
        behavior.apply(LabEvent(.command, run: 2, point: point), after: hud, now: 1)
        XCTAssertEqual(behavior.focus(at: 1.1), point)
        XCTAssertNil(behavior.focus(at: 3))
        behavior.apply(LabEvent(.instruction, run: 3), after: hud, now: 2)
        XCTAssertEqual(behavior.reaction?.expression, .startled)
        XCTAssertNil(behavior.focus(at: 2))
        let old = behavior
        behavior.apply(LabEvent(.failed, run: 1), after: hud, now: 3)
        XCTAssertEqual(behavior, old)
        XCTAssertEqual(VisiBehavior.direction(from: .zero, to: CGPoint(x: 900, y: -450)).x, 0.78, accuracy: 0.001)
        XCTAssertEqual(VisiBehavior.direction(from: .zero, to: CGPoint(x: 900, y: -450)).y, -0.39, accuracy: 0.001)
    }

    func testFieldAndCueLifetimes() {
        var behavior = VisiBehavior(), hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 1))
        behavior.apply(LabEvent(.avatar, run: 1, cue: AvatarCue("visi warm tilt")), after: hud, now: 1)
        behavior.apply(LabEvent(.command, run: 1, turn: 2, verb: "type"), after: hud, now: 1.1)
        XCTAssertEqual(behavior.reaction?.gesture, .tilt)
        behavior.apply(LabEvent(.avatar, run: 1, turn: 1, point: .zero), after: hud, now: 1.2)
        XCTAssertNil(behavior.focus(at: 1.2))
        behavior.apply(LabEvent(.avatar, run: 1, turn: 2, point: .zero), after: hud, now: 1.3)
        XCTAssertEqual(behavior.focus(at: 1.4), .zero)
        behavior.listen(interrupting: true, now: 1.5)
        XCTAssertNil(behavior.focus(at: 1.6))
        XCTAssertEqual(behavior.reaction?.expression, .startled)
    }
}
