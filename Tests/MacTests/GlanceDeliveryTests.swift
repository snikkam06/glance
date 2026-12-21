import AppKit
import SkySteerCore
import XCTest
@testable import MacDesktop

final class GlanceDeliveryTests: XCTestCase {
    func testAlignedEventsUseGlobalPointsAndOneOrderedSystemBatchWithoutPosting() throws {
        let sink = EventSink(), point = CGPoint(x: 310.5, y: 210.25)
        var target = PointerDestination(pid: 123456, window: 12345, origin: CGPoint(x: 125, y: 50))
        target.alignCursor = true
        let cases: [(InputAction, [CGEventType])] = [
            (.click(point, count: 1), [.mouseMoved, .leftMouseDown, .leftMouseUp]),
            (.rightClick(point), [.mouseMoved, .rightMouseDown, .rightMouseUp]),
            (.move(point), [.mouseMoved])
        ]
        for (action, expected) in cases {
            guard case .systemPointer(let recipient, let events) = try sink.delivery(for: action, destination: target)
            else { return XCTFail("Expected foreground system delivery") }
            XCTAssertEqual(recipient, target)
            var sent: [CGEventType] = []
            try EventSink.deliverSystemPointer(events, busy: false) {
                sent.append($0.type)
                XCTAssertEqual($0.location, point)
                XCTAssertEqual($0.getIntegerValueField(.eventSourceUserData), sink.marker)
            }
            XCTAssertEqual(sent, expected)
            XCTAssertThrowsError(try EventSink.deliverSystemPointer(events, busy: true) { _ in XCTFail() })
        }
        for action in [InputAction.dragDown(point), .dragMove(point), .dragUp(point), .scroll(point, lines: 2)] {
            guard case .pointer = try sink.delivery(for: action, destination: target) else { return XCTFail() }
        }
    }

    func testSystemHitTestRequiresBothTheForegroundAppAndExactWindow() throws {
        let target = PointerDestination(pid: 42, window: 123, origin: .zero)
        try EventSink.checkRecipient(target, hit: 123, front: 42)
        XCTAssertThrowsError(try EventSink.checkRecipient(target, hit: 0, front: 42))
        XCTAssertThrowsError(try EventSink.checkRecipient(target, hit: 124, front: 42))
        XCTAssertThrowsError(try EventSink.checkRecipient(target, hit: 123, front: nil))
        XCTAssertThrowsError(try EventSink.checkRecipient(target, hit: 123, front: 77))
        let primary = CGRect(x: 0, y: 0, width: 1470, height: 956)
        XCTAssertEqual(PointerDestination.appKitPoint(CGPoint(x: 264.25, y: 103.5), primary: primary),
                       CGPoint(x: 264.25, y: 852.5))
        XCTAssertEqual(PointerDestination.appKitPoint(CGPoint(x: -50, y: -20), primary: primary), CGPoint(x: -50, y: 976))
    }

    func testIndependentPointerEventsAreWindowDirectedWithoutPosting() throws {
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
