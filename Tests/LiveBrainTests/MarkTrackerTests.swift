import XCTest
@testable import LiveBrain

final class MarkTrackerTests: XCTestCase {
    private let center = CGPoint(x: 80, y: 56)

    /// A small asymmetric subject on a uniform page.
    private func frame(_ subjects: [CGPoint], display: CGRect = CGRect(x: 0, y: 0, width: 240, height: 180),
                       id: Int = 1) -> LiveFrame {
        let width = 240, height = 180
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for p in subjects {
            for y in -10...10 where (0..<height).contains(Int(p.y) + y) {
                for x in -13...13 where (0..<width).contains(Int(p.x) + x) {
                    let i = ((Int(p.y) + y) * width + Int(p.x) + x) * 4
                    pixels[i] = x < 4 && y < 2 ? 30 : 120
                    pixels[i + 1] = y < 3 ? 200 : 10
                    pixels[i + 2] = x < 2 ? 50 : 230
                }
            }
        }
        let signature = pixels.withUnsafeBufferPointer {
            Signature.of(bgra: $0.baseAddress!, width: width, height: height, stride: width * 4)
        }
        return LiveFrame(id: id, jpeg: Data(), geometry: LiveGeometry(display: display, pixels: CGSize(width: width, height: height)),
                         capturedAt: Double(id), signature: signature, pixels: pixels, width: width, height: height)
    }

    func testAnnotationMovesWithItsSubjectNotTheSidebar() {
        let fixed = CGPoint(x: 190, y: 40)
        let dot = ScreenMark(kind: .point, start: fixed, end: fixed)
        let arrow = ScreenMark(kind: .arrow, start: CGPoint(x: 15, y: 17), end: center, label: "A")
        let marks = [dot, arrow]
        var tracker = MarkTracker(marks: marks, frame: frame([center, fixed]))
        XCTAssertEqual(tracker.update(frame([center, fixed])), marks)
        let scrolled = CGPoint(x: 80, y: 132)
        XCTAssertEqual(tracker.update(frame([scrolled, fixed], id: 2)), [
            dot, ScreenMark(kind: .arrow, start: CGPoint(x: 15, y: 93), end: scrolled, label: "A"),
        ])
        let panned = CGPoint(x: 99, y: 119)
        XCTAssertEqual(tracker.update(frame([panned, fixed], id: 3)), [
            dot, ScreenMark(kind: .arrow, start: CGPoint(x: 34, y: 80), end: panned, label: "A"),
        ])
        XCTAssertEqual(tracker.update(frame([fixed], id: 4)), [dot])
    }

    func testRectanglesFollowTheCenterInGlobalDisplayPoints() {
        let display = CGRect(x: -480, y: 100, width: 480, height: 270)
        for kind in [ScreenMark.Kind.ring, .highlight] {
            let mark = ScreenMark(kind: kind, start: CGPoint(x: -406, y: 148), end: CGPoint(x: -234, y: 220))
            var tracker = MarkTracker(marks: [mark], frame: frame([center], display: display))
            XCTAssertEqual(tracker.update(frame([CGPoint(x: 182, y: 56)], display: display, id: 2)), [
                ScreenMark(kind: kind, start: CGPoint(x: -202, y: 148), end: CGPoint(x: -30, y: 220)),
            ])
            XCTAssertEqual(tracker.update(frame([center], display: display, id: 3)), [mark])
        }
    }

    func testLossIsPermanentOnAmbiguityDisappearanceOrSurfaceChange() {
        let dot = ScreenMark(kind: .point, start: center, end: center)
        let original = frame([center])
        for lost in [frame([CGPoint(x: 80, y: 32), CGPoint(x: 80, y: 128)], id: 2),
                     frame([], id: 2), frame([center], display: CGRect(x: 1, y: 1, width: 240, height: 180), id: 2),
                     LiveFrame(id: 2, jpeg: Data(), geometry: original.geometry, capturedAt: 2)] {
            var tracker = MarkTracker(marks: [dot], frame: original)
            XCTAssertEqual(tracker.update(lost), [])
            XCTAssertEqual(tracker.update(frame([center], id: 3)), [])
        }
    }

    func testFlatPatchDoesNotRemainOverAChangedScene() {
        let dot = ScreenMark(kind: .point, start: center, end: center)
        var tracker = MarkTracker(marks: [dot], frame: frame([]))
        XCTAssertEqual(tracker.update(frame([], id: 2)), [dot])
        XCTAssertEqual(tracker.update(frame([CGPoint(x: 180, y: 115)], id: 3)), [])
    }

    func testThinStrokesStillMatchAfterHalfPixelResampling() {
        let base = makeFrame(id: 1, fill: 255)
        func strokes(shift: Int, soften: Bool) -> LiveFrame {
            var pixels = base.pixels
            let rows = [(-16, 37), (-9, 24), (-5, 42), (2, 40), (7, 44), (11, 26), (16, 21)]
            for (offset, length) in rows {
                for x in 58..<(58 + length) {
                    let i = 4 * ((56 + offset + shift) * base.width + x)
                    for channel in 0..<3 {
                        pixels[i + channel] = soften ? 127 : 0
                        if soften { pixels[i + 4 * base.width + channel] = 128 }
                    }
                }
            }
            return LiveFrame(id: shift, jpeg: Data(), geometry: base.geometry, capturedAt: Double(shift),
                             pixels: pixels, width: base.width, height: base.height)
        }
        let dot = ScreenMark(kind: .point, start: center, end: center)
        var tracker = MarkTracker(marks: [dot], frame: strokes(shift: 0, soften: false))
        let result = tracker.update(strokes(shift: 20, soften: true))
        XCTAssertEqual(result.first?.start.y ?? 0, center.y + 20.5, accuracy: 0.5)
    }

    func testCornerAndInvalidCoordinates() {
        let corner = ScreenMark(kind: .point, start: .zero, end: .zero)
        let invalid = ScreenMark(kind: .line, start: .zero, end: CGPoint(x: -1, y: 10))
        var tracker = MarkTracker(marks: [corner, invalid], frame: frame([.zero]))
        XCTAssertEqual(tracker.update(frame([.zero], id: 2)), [corner])
    }
}
