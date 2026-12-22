import AppKit
import LiveBrain
import SwiftUI
import XCTest
@testable import SkySteerApp

@MainActor final class AnnotationPanelTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 0, width: 480, height: 240)
    private let point = CGPoint(x: 60, y: 60)

    func testCaptionsStayOnScreenAndAvoidOtherLabelsAndTargets() {
        let edge = CGPoint(x: 479, y: 1)
        let marks = [
            ScreenMark(kind: .point, start: point, end: point, label: "One"),
            ScreenMark(kind: .point, start: point, end: point, label: "Two"),
            ScreenMark(kind: .point, start: edge, end: edge, label: String(repeating: "A", count: 80)),
            ScreenMark(kind: .point, start: .zero, end: .zero),
        ]
        let captions = AnnotationLayout.captions(marks, visible: visible)
        XCTAssertNil(captions[3])
        let boxes = captions.compactMap { $0 }
        XCTAssertEqual(boxes.count, 3)
        for (index, box) in boxes.enumerated() {
            XCTAssertTrue(visible.contains(box))
            XCTAssertFalse(boxes.prefix(index).contains { $0.intersects(box) })
            XCTAssertFalse(marks.contains { AnnotationLayout.bounds($0).intersects(box) })
        }
    }

    func testStaticInkAtQuartzCoordinatesWithReducedMotion() throws {
        let marks = [
            ScreenMark(kind: .point, start: point, end: point),
            ScreenMark(kind: .ring, start: .init(x: 190, y: 90), end: .init(x: 110, y: 30)),
            ScreenMark(kind: .highlight, start: .init(x: 230, y: 30), end: .init(x: 300, y: 90)),
            ScreenMark(kind: .arrow, start: .init(x: 350, y: 30), end: .init(x: 425, y: 90)),
            ScreenMark(kind: .line, start: .init(x: 50, y: 190), end: .init(x: 430, y: 190)),
        ]
        let view = AnnotationCanvas(marks: marks, visible: visible, reduceMotion: true)
            .frame(width: visible.width, height: visible.height)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
        func alpha(_ x: Int, _ y: Int) -> CGFloat { image.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        XCTAssertGreaterThan(alpha(60, 44), 0.9)
        XCTAssertLessThan(alpha(60, 60), 0.05, "Leave the pointed-at content visible")
        XCTAssertGreaterThan(alpha(150, 30), 0.9)
        XCTAssertLessThan(alpha(150, 60), 0.05)
        XCTAssertGreaterThan(alpha(265, 60), 0.2)
        XCTAssertLessThan(alpha(265, 60), 0.4)
        XCTAssertGreaterThan(alpha(425, 90), 0.9)
        XCTAssertGreaterThan(alpha(240, 190), 0.9)
        XCTAssertLessThan(alpha(240, 150), 0.05)
    }

    func testTrackingReusesClickThroughWindowAndClearReleasesContents() throws {
        let panel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let overlay = AnnotationPanel(window: panel)
        overlay.show([ScreenMark(kind: .point, start: point, end: point)])
        XCTAssertTrue(panel.shown)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        let view = try XCTUnwrap(panel.contentView)
        overlay.show([ScreenMark(kind: .point, start: .zero, end: .zero)])
        XCTAssertTrue(panel.contentView === view)
        overlay.show([])
        XCTAssertFalse(panel.shown)
        XCTAssertNil(panel.contentView)
    }
}
