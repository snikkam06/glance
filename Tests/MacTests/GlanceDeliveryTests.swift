import AppKit
import SkySteerCore
import XCTest
@testable import MacDesktop

final class GlanceDeliveryTests: XCTestCase {
    func testAlignmentHappensOnceBeforeDirectedClickAndNeverDuringPreparation() throws {
        let sink = EventSink(), point = CGPoint(x: 310, y: 210)
        var destination = PointerDestination(pid: 123456, window: 12345, origin: CGPoint(x: 125, y: 50))
        let click = InputAction.click(point, count: 1)
        XCTAssertNil(EventSink.alignment(for: click, destination: destination))
        destination.alignCursor = true
        for action in [click, .rightClick(point), .move(point)] {
            XCTAssertEqual(EventSink.alignment(for: action, destination: destination), point)
        }
        for action in [InputAction.dragDown(point), .dragMove(point), .dragUp(point), .scroll(point, lines: 2)] {
            XCTAssertNil(EventSink.alignment(for: action, destination: destination))
        }
        guard case .pointer(_, let events) = try sink.delivery(for: click, destination: destination) else { return XCTFail() }
        var sequence: [String] = []
        try EventSink.deliverPointer(events, align: point, busy: { false }, warp: {
            XCTAssertEqual($0, point)
            sequence.append("align")
            return .success
        }, send: {
            XCTAssertEqual(NSEvent(cgEvent: $0)?.windowNumber, destination.window)
            XCTAssertEqual($0.location, point)
            XCTAssertEqual($0.getIntegerValueField(.eventSourceUserData), sink.marker)
            sequence.append($0.type == .mouseMoved ? "move" : $0.type == .leftMouseDown ? "down" : "up")
        })
        XCTAssertEqual(sequence, ["align", "move", "down", "up"])
        func types(_ action: InputAction) throws -> [CGEventType] {
            guard case .pointer(let pid, let events) = try sink.delivery(for: action, destination: destination)
            else { XCTFail("Pointer used the keyboard path"); return [] }
            XCTAssertEqual(pid, destination.pid)
            return events.map(\.type)
        }
        XCTAssertEqual(try types(.rightClick(point)), [.mouseMoved, .rightMouseDown, .rightMouseUp])
        XCTAssertEqual(try types(.move(point)), [.mouseMoved])
        destination.alignCursor = false
        XCTAssertEqual(try types(click), [.leftMouseDown, .leftMouseUp])
        for held in [true, false] {
            XCTAssertThrowsError(try EventSink.deliverPointer(events, align: point, busy: { held }, warp: { _ in
                XCTAssertFalse(held)
                return .failure
            }, send: { _ in XCTFail("Unsafe or failed alignment must suppress the click") }))
        }
    }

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
