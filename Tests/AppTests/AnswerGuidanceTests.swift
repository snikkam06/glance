import AppKit
import LiveBrain
import SkySteerCore
import XCTest
@testable import SkySteerApp

@MainActor final class AnswerGuidanceTests: XCTestCase {
    private final class Frames: LiveFrameSource, Sendable {
        let latest: LiveFrame?
        var checkedAt: Double { nowMs() }
        init(_ frame: LiveFrame) { latest = frame }
    }

    func testOnlyMatchingAnswerCanShowMarksAndClosingCancelsCallbacks() async {
        let display = CGRect(x: 0, y: 0, width: 100, height: 60)
        let frame = LiveFrame(id: 1, jpeg: Data(), geometry: LiveGeometry(display: display, longEdge: 100),
                              capturedAt: nowMs(), pixels: Array(repeating: 90, count: 24000), width: 100, height: 60)
        let frames = Frames(frame)
        let mark = ScreenMark(kind: .ring, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 40))
        var shown = [[ScreenMark]]()
        let guidance = AnswerGuidance { marks, first in
            if !marks.isEmpty { XCTAssertTrue(first) }
            shown.append(marks)
        }
        guidance.prepare([mark], run: 2, frame: frame, frames: frames)
        guidance.open(run: 1)
        await drainMain()
        XCTAssertTrue(shown.isEmpty)
        guidance.open(run: 2)
        for _ in 0..<100 where shown.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        guidance.open(run: 2)
        XCTAssertEqual(shown, [[mark]])
        guidance.dismiss()
        XCTAssertEqual(shown.last, [])
        guidance.prepare([mark], run: 3, frame: frame, frames: frames)
        guidance.open(run: 3)
        guidance.reset()
        await drainMain()
        XCTAssertEqual(shown.filter { !$0.isEmpty }, [[mark]])
    }

    func testIllustrationGetsSpaceAndDoesNotSurviveAnotherTask() {
        let part = FigurePart(shape: .sphere, tint: .teal, center: .zero, size: SIMD3(2, 2, 2), label: "A")
        var hud = HUDState()
        hud.apply(LabEvent(.answered, run: 1, note: "Diagram", figure: [part]))
        XCTAssertEqual(hud.figure, [part])
        let size = AnswerBubbleController.cardSize("Diagram", hasFigure: true)
        XCTAssertGreaterThan(size.height, BubbleLayout.figureHeight)
        XCTAssertEqual(size.width, BubbleLayout.width)
        hud.apply(LabEvent(.instruction, run: 2))
        XCTAssertTrue(hud.figure.isEmpty)
    }

    func testCardLeavesRoomForBothMarksAndStaysSteady() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let card = CGRect(x: 440, y: 400, width: 440, height: 100)
        let marks = [CGRect(x: 500, y: 420, width: 120, height: 60), CGRect(x: 690, y: 400, width: 80, height: 60)]
        let place = BubbleLayout.avoiding(marks, current: card, in: screen)
        XCTAssertTrue(screen.contains(place.card))
        XCTAssertFalse(marks.contains { $0.intersects(place.card) })
        XCTAssertEqual(BubbleLayout.avoiding(marks, current: place.card, in: screen), place)
    }

    func testFlightArcsAboveTargetTracksScrollAndReturnsWithoutClick() throws {
        let home = CGPoint(x: 30, y: 200), target = CGPoint(x: 1030, y: 200)
        var motion = GlanceMotion(home: home, now: 0, reduced: false)
        motion.point(at: target, home: home, now: 0)
        let apex = try XCTUnwrap(motion.frame(at: 0.25))
        XCTAssertEqual(apex.tip, CGPoint(x: 530, y: 160))
        XCTAssertGreaterThan(apex.scale, 1)
        XCTAssertGreaterThan(apex.gaze.x, 0)
        XCTAssertNil(apex.ripple)
        XCTAssertEqual(motion.frame(at: 0.5)?.tip, target)
        let moved = CGPoint(x: 1030, y: 120)
        motion.point(at: moved, home: home, now: 2)
        XCTAssertEqual(motion.frame(at: 2)?.tip, moved)
        XCTAssertLessThan(try XCTUnwrap(motion.frame(at: 3.65)).tip.x, moved.x)
        XCTAssertNil(motion.frame(at: 4))
        var still = GlanceMotion(home: home, now: 0, reduced: true)
        still.point(at: target, home: home, now: 0)
        XCTAssertEqual(still.frame(at: 0)?.tip, target)
        XCTAssertNil(still.frame(at: 3))
    }

    func testCompanionUsesMainScreenAndPointsInwardAtEdges() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 600)
        XCTAssertEqual(GlanceMotion.companion(at: .init(x: 100, y: 500), screen: screen), CGPoint(x: 135, y: 125))
        XCTAssertEqual(GlanceMotion.companion(at: .init(x: 990, y: 10), screen: screen), CGPoint(x: 955, y: 565))
        XCTAssertNil(GlanceMotion.companion(at: .init(x: -30, y: 30), screen: screen))
    }
}
