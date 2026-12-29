import AppKit
import SkySteerCore
import XCTest
@testable import MacDesktop

final class GlanceDeliveryTests: XCTestCase {
    @MainActor func testLocalFocusIsAPairedAppNotificationWithNoMouseOrKey() throws {
        let sink = EventSink()
        XCTAssertNil(try sink.prepareFocus(), "A shared desktop must never simulate activation")
        for entering in [true, false] {
            let event = try sink.focusEvent(entering: entering)
            let notification = try XCTUnwrap(NSEvent(cgEvent: event))
            XCTAssertEqual(notification.type, .appKitDefined)
            XCTAssertEqual(notification.subtype, entering ? .applicationActivated : .applicationDeactivated)
            XCTAssertEqual(notification.windowNumber, 0)
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), sink.marker)
        }
    }

    func testScopedInputCannotFallBackToTheSystemKeyboardOrMouse() throws {
        let sink = EventSink(), point = CGPoint(x: 364.5, y: 120.25)
        let app: pid_t = 123456
        var target = PointerDestination(pid: app, window: 9, origin: CGPoint(x: 100, y: 37))
        let clicks: [(InputAction, [CGEventType])] = [
            (.click(point, count: 1), [.mouseMoved, .leftMouseDown, .leftMouseUp]),
            (.rightClick(point), [.mouseMoved, .rightMouseDown, .rightMouseUp]),
            (.move(point), [.mouseMoved]),
            (.click(point, count: 2), [.leftMouseDown, .leftMouseUp]),
            (.dragDown(point), [.mouseMoved, .leftMouseDown]), (.dragUp(point), [.leftMouseUp])
        ]
        for (action, types) in clicks {
            guard case .pointer(let pid, let events) = try sink.delivery(for: action, destination: target, scopedTo: app)
            else { return XCTFail("Expected directed input") }
            XCTAssertEqual(pid, app)
            XCTAssertEqual(events.map(\.type), types)
            for event in events {
                XCTAssertEqual(NSEvent(cgEvent: event)?.windowNumber, target.window)
                XCTAssertEqual(event.location, point)
                XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), sink.marker)
            }
            XCTAssertThrowsError(try sink.delivery(for: action, destination: target, scopedTo: app + 1))
            XCTAssertThrowsError(try sink.delivery(for: action, destination: nil, scopedTo: app))
        }
        target.alignCursor = true
        XCTAssertThrowsError(try sink.delivery(for: .move(point), destination: target, scopedTo: app))
        for action in [InputAction.text("abc"), .key(try XCTUnwrap(KeyChord("cmd+f")))] {
            guard case .applicationKeyboard(let pid, let events) = try sink.delivery(for: action, destination: nil, scopedTo: app)
            else { return XCTFail("A scoped keystroke reached the system keyboard") }
            XCTAssertEqual(pid, app)
            XCTAssertEqual(events.last?.flags, [])
            XCTAssertThrowsError(try sink.delivery(for: action, destination: nil, scopedTo: 0))
            XCTAssertThrowsError(try sink.delivery(for: action, destination: nil, scopedTo: getpid()))
        }
        let blocked = try XCTUnwrap(KeyChord("ctrl+cmd+q"))
        XCTAssertThrowsError(try sink.delivery(for: .key(blocked), destination: nil, scopedTo: app))
    }

    @MainActor func testPacedPointerInputStaysAtTheCheckedTarget() throws {
        let sink = EventSink(humanizeInput: true)
        let point = CGPoint(x: 310, y: 210)
        var target = PointerDestination(pid: 123456, window: 9, origin: .zero)
        for aligned in [false, true] {
            target.alignCursor = aligned
            let delivery = try sink.delivery(for: .click(point, count: 1), destination: target)
            switch delivery {
            case .pointer(_, let events), .systemPointer(_, let events):
                XCTAssertTrue(events.allSatisfy { $0.location == point })
                XCTAssertEqual(events.filter { $0.type == .leftMouseDown }.count, 1)
                XCTAssertEqual(events.filter { $0.type == .leftMouseUp }.count, 1)
            default: XCTFail("Expected a pointer event")
            }
        }
    }

    func testAlignedEventsUseGlobalPointsAndOneOrderedSystemBatchWithoutPosting() throws {
        let sink = EventSink(), point = CGPoint(x: 310.5, y: 210.25)
        var target = PointerDestination(pid: 123456, window: 12345, origin: CGPoint(x: 125, y: 50))
        target.alignCursor = true
        let cases: [(InputAction, [CGEventType])] = [
            (.click(point, count: 2), [.mouseMoved, .leftMouseDown, .leftMouseUp]),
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
