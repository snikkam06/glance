import AppKit
import SkySteerCore
import XCTest
@testable import MacDesktop

final class GlanceDeliveryTests: XCTestCase {
    func testAllPointerEventsAreWindowDirectedWithoutPosting() throws {
        let sink = EventSink(), point = CGPoint(x: 310, y: 210)
        let destination = PointerDestination(pid: 123456, window: 12345, origin: CGPoint(x: 125, y: 50))
        let symbol = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventGetWindowLocation"))
        let localPoint = unsafeBitCast(symbol, to: (@convention(c) (CGEvent) -> CGPoint).self)
        let actions: [InputAction] = [.move(point), .click(point, count: 1), .click(point, count: 2),
                                      .rightClick(point), .scroll(point, lines: 4),
                                      .dragDown(point), .dragMove(point), .dragUp(point)]
        for action in actions {
            guard case .pointer(let pid, let events) = try sink.delivery(for: action, destination: destination)
            else { return XCTFail("Pointer used the keyboard path") }
            XCTAssertEqual(pid, destination.pid)
            for event in events {
                XCTAssertEqual(NSEvent(cgEvent: event)?.windowNumber, destination.window)
                XCTAssertEqual(event.location, point)
                XCTAssertEqual(localPoint(event), CGPoint(x: 185, y: 160))
                XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), sink.marker)
                if event.type == .scrollWheel { XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventDeltaAxis1), -4) }
            }
            XCTAssertThrowsError(try sink.delivery(for: action, destination: nil))
            XCTAssertThrowsError(try sink.delivery(for: action, destination: .init(pid: getpid(), window: 1, origin: .zero)))
        }
        guard case .keyboard = try sink.delivery(for: .text("x"), destination: nil) else { return XCTFail() }
    }
}
