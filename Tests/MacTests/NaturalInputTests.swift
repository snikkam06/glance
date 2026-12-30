import CoreGraphics
import SkySteerCore
import XCTest
@testable import MacDesktop

final class NaturalInputTests: XCTestCase {
    func testASCIICharactersUseRealKeyCodesAndShiftFlags() throws {
        let sink = EventSink(humanizeInput: true)
        let events = try sink.build(.text("A!a1 "))
        let downs = events.filter { $0.type == .keyDown }
        XCTAssertEqual(downs.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [0, 18, 0, 18, 49])
        XCTAssertTrue(downs[0].flags.contains(.maskShift), "uppercase A")
        XCTAssertTrue(downs[1].flags.contains(.maskShift), "shifted punctuation")
        XCTAssertEqual(downs[2].flags, [], "lowercase a")
        XCTAssertEqual(downs[3].flags, [], "digit 1")
        XCTAssertEqual(downs[4].flags, [], "space")
    }

    func testShiftedTextLeavesNextCharacterAndShortcutUnmodified() throws {
        // Model a keyboard that retains the last posted event's flags between presses.
        final class Keyboard: @unchecked Sendable {
            var flags: CGEventFlags = []
            var downs = 0
            func receive(_ event: CGEvent) {
                flags = event.flags
                if event.type == .keyDown { downs += 1 }
            }
        }
        let sink = EventSink(humanizeInput: true), keyboard = Keyboard()
        let actions = "a:/Bz!?".map { InputAction.text(String($0)) } + [.key(try XCTUnwrap(KeyChord("cmd+a")))]
        for action in actions {
            var events: [CGEvent] = []
            try EventSink.deliverKeyboard(sink.build(action), held: keyboard.flags) { events.append($0) }
            let release = try XCTUnwrap(EventSink.dispatch(events, delay: 0.1) { keyboard.receive($0) })
            release.send()
            XCTAssertEqual(keyboard.flags, [])
        }
        XCTAssertEqual(keyboard.downs, actions.count)
    }

    func testShiftedTextNeverReleasesUsersShift() throws {
        let events = try EventSink(humanizeInput: true).build(.text("!"))
        var sent: [CGEvent] = []
        try EventSink.deliverKeyboard(events, held: .maskShift) { sent.append($0) }
        XCTAssertEqual(sent.map(\.type), [.keyDown, .keyUp])
        XCTAssertTrue(sent.allSatisfy { $0.flags.contains(.maskShift) })
        XCTAssertThrowsError(try EventSink.deliverKeyboard(events, held: .maskCommand) { _ in XCTFail() }) {
            XCTAssertEqual($0 as? Rejection, .modifierConflict)
        }
    }

    func testDefaultTypingPreservesUnicodeOnlyEvents() throws {
        let events = try EventSink().build(.text("B!b1 "))
        for event in events {
            XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 0)
            XCTAssertEqual(event.flags, [])
        }
    }

    func testPressDefersOnlyMatchingReleases() throws {
        final class Recorder: @unchecked Sendable {
            var types: [CGEventType] = []
        }
        let sink = EventSink(humanizeInput: true)
        let cases: [(InputAction, [CGEventType], [CGEventType])] = [
            (.text("a"), [.keyDown], [.keyUp]),
            (.text(":"), [.flagsChanged, .keyDown], [.keyUp, .flagsChanged]),
            (.key(KeyChord("cmd+a")!), [.flagsChanged, .keyDown], [.keyUp, .flagsChanged]),
            (.click(.zero, count: 1), [.leftMouseDown], [.leftMouseUp]),
            (.rightClick(.zero), [.rightMouseDown], [.rightMouseUp])
        ]
        for (action, down, up) in cases {
            let recorder = Recorder()
            let events = try sink.build(action)
            let release = try XCTUnwrap(EventSink.dispatch(events, delay: 0.1) { recorder.types.append($0.type) })
            XCTAssertEqual(recorder.types, down)
            XCTAssertEqual(release.delay, 0.1)
            release.send()
            XCTAssertEqual(recorder.types, down + up)
        }
    }

    func testNormalDeliveryKeepsItsExistingEventOrder() throws {
        let sink = EventSink()
        let keys = try sink.build(.text("ab"))
        var sent: [CGEventType] = []
        try EventSink.deliverKeyboard(keys, held: []) { sent.append($0.type) }
        XCTAssertEqual(sent, [.keyDown, .keyUp, .keyDown, .keyUp])
    }

    func testPointerGlideEmitsRealMouseMovedEventsAlongThePath() throws {
        let event = try EventSink.mouseMovedEvent(at: CGPoint(x: 123, y: 456), marker: 99)
        XCTAssertEqual(event.type, .mouseMoved)
        XCTAssertEqual(event.location, CGPoint(x: 123, y: 456))
        XCTAssertEqual(event.flags, [])
        XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), 99)
        XCTAssertGreaterThan(event.timestamp, 0)
    }
}
