import CoreGraphics
import XCTest
@testable import LiveBrain

@MainActor final class IndependentWorkspaceTests: XCTestCase {
    func testRestoreCanOnlyRepositionExistingMonitorsWithUnchangedSizesAndPrimary() {
        let main = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let second = CGRect(x: 1600, y: -900, width: 1200, height: 900)
        let left = second.offsetBy(dx: -2800, dy: 900)
        let before: AppDisplay.Layout = [1: main, 2: second]
        func repair(_ after: AppDisplay.Layout) -> AppDisplay.Layout {
            AppDisplay.displaced(before: before, after: after, primary: 1)
        }
        XCTAssertEqual(repair([1: main, 2: left]), [2: second])
        XCTAssertTrue(repair(before).isEmpty)
        XCTAssertTrue(repair([1: main]).isEmpty)
        XCTAssertTrue(repair([1: main, 3: left]).isEmpty)
        XCTAssertTrue(repair([1: main, 2: left, 3: second]).isEmpty)
        XCTAssertTrue(repair([1: main, 2: left.insetBy(dx: 3, dy: 0)]).isEmpty)
        XCTAssertTrue(repair([1: main.offsetBy(dx: 1200, dy: 0), 2: left]).isEmpty)
    }

    func testPlacementUsesOutsideCornerEvenWhenMonitorsHaveNegativeOrigins() throws {
        let main = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let right = CGRect(x: 1600, y: -450, width: 1280, height: 900)
        let above = right.offsetBy(dx: 0, dy: -900)
        let displays = [main, right, above, main.offsetBy(dx: -1600, dy: 200)]
        let origin = try XCTUnwrap(AppDisplay.origin(beside: displays, size: main.size))
        XCTAssertEqual(origin, CGPoint(x: 2880, y: -2350))
        let panel = CGRect(origin: origin, size: main.size)
        XCTAssertFalse(displays.contains { $0.intersects(panel) })
        XCTAssertNil(AppDisplay.origin(beside: [], size: main.size))
        for invalid in [CGFloat.infinity, .nan, -1, 0, 255.5, 16385] {
            XCTAssertNil(AppDisplay.origin(beside: displays, size: CGSize(width: invalid, height: main.height)))
            XCTAssertNil(AppDisplay.origin(beside: displays, size: CGSize(width: main.width, height: invalid)))
        }
    }

    func testWindowAndIndependentPointerUseTheSameDisplayOrigin() throws {
        let source = CGRect(x: -1200, y: -50, width: 1200, height: 900)
        let panel = CGRect(x: 1600, y: -1000, width: 1600, height: 1000)
        let frame = CGRect(x: -1100, y: 30, width: 900, height: 700)
        let mapped = IndependentWorkspace.position(of: frame, from: source, in: panel)
        XCTAssertEqual(mapped, CGPoint(x: 1700, y: -920))
        let geometry = LiveGeometry(display: panel, longEdge: 1280, applicationPID: 42)
        XCTAssertEqual(geometry.point(80, 64), mapped)
        XCTAssertNotEqual(geometry, LiveGeometry(display: panel, longEdge: 1280))
        XCTAssertNotEqual(geometry, LiveGeometry(display: panel, longEdge: 1280, applicationPID: 77))
    }

    func testPartiallyVisibleWindowsFitButHiddenOrOversizedOnesDoNotMove() {
        let source = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let panel = source.offsetBy(dx: 1600, dy: -900)
        let frame = CGRect(x: 1400, y: -50, width: 800, height: 650)
        XCTAssertEqual(IndependentWorkspace.position(of: frame, from: source, in: panel), CGPoint(x: 2400, y: -868))
        XCTAssertNil(IndependentWorkspace.position(of: source, from: source, in: panel))
        XCTAssertNil(IndependentWorkspace.position(of: frame.offsetBy(dx: 500, dy: 0), from: source, in: panel))
    }
}
