import SkySteerCore
import XCTest
@testable import LiveBrain

@MainActor final class GlanceRoutingTests: XCTestCase {
    private final class Sink: PreparedInputSink, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [PointerDestination?] = []
        var destinations: [PointerDestination?] { lock.withLock { sent } }
        func checkListening() throws {}
        func perform(_ action: InputAction) throws { XCTFail("Bypassed preparation") }
        func prepare(_ action: InputAction, destination: PointerDestination?) throws -> @Sendable () throws -> Void {
            { [self] in lock.withLock { sent.append(destination) } }
        }
    }

    private final class Capsule: LiveCapsule {
        var windowID: Int? { nil }
        var actions: [InputAction] = []
        func moveAside() {}
        func pointerPosted(_ action: InputAction) { actions.append(action) }
    }

    func testOnlyCheckedForegroundMenuAndHoverTargetsAlignTheCursor() async throws {
        let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop()
        let frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        var context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: 42, alignMenuPointer: true)
        func perform(_ line: String) async throws {
            let result = await executor.perform(try Step(line: line), context)
            XCTAssertTrue(result.ran)
        }
        try await perform("menu 70 20 right")
        try await perform("move 60 70")
        try await perform("click 40 40")
        context.followingMenu = true
        try await perform("click 80 80")
        context.alignMenuPointer = false
        try await perform("menu 70 20 hover")
        context.alignMenuPointer = true
        desktop.front = (71, "com.example.other")
        try await perform("menu 70 20 click")
        XCTAssertEqual(sink.destinations.map { $0?.alignCursor }, [true, true, false, true, false, false])
        desktop.front = (42, "com.example.editor")
        desktop.targets = [known("Secret", role: "AXTextField", isPassword: true)]
        let blocked = await executor.perform(try Step(line: "menu 70 20 hover"), context)
        XCTAssertFalse(blocked.ran)
        gate.advance(stop: true)
        let stopped = await executor.perform(try Step(line: "menu 70 20 hover"), context)
        XCTAssertFalse(stopped.ran)
        XCTAssertEqual(sink.destinations.count, 6)
    }

    func testWindowUnderPointReceivesClickAndScrollOnlyAfterChecks() async throws {
        let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop(), capsule = Capsule()
        desktop.capsule = capsule
        let bounds = CGRect(x: 50, y: 20, width: 100, height: 70)
        desktop.windowList.insert(WindowStamp(id: 17, pid: 99, bounds: bounds, isOwn: false), at: 0)
        let frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList, front: 42)
        desktop.targets = [LiveTarget(), LiveTarget()]
        for line in ["click 100 60", "scroll 100 60 down 3"] {
            let result = await executor.perform(try Step(line: line), context)
            XCTAssertTrue(result.ran)
        }
        let recipient = PointerDestination(pid: 99, window: 17, origin: bounds.origin)
        XCTAssertEqual(sink.destinations, [recipient, recipient])
        gate.advance(stop: true)
        let stale = await executor.perform(try Step(line: "click 100 60"), context)
        XCTAssertFalse(stale.ran)
        XCTAssertEqual(sink.destinations.count, 2)
        XCTAssertEqual(capsule.actions.count, 2)
    }

    func testCrossWindowDragAndEmergencyReleaseStayWithOriginalRecipient() throws {
        let sink = Sink(), gate = LiveGate(), ticket = gate.ticket
        let origin = PointerDestination(pid: 42, window: 2, origin: .zero)
        let other = PointerDestination(pid: 92, window: 3, origin: CGPoint(x: 100, y: 0))
        try gate.post(.dragDown(.zero), run: ticket, sink: sink, revision: nil, destination: origin)
        try gate.post(.dragMove(other.origin), run: ticket, sink: sink, revision: nil, destination: other)
        gate.advance(stop: true)
        XCTAssertEqual(sink.destinations, [origin, origin, origin])
        XCTAssertFalse(gate.isHolding)
        XCTAssertThrowsError(try gate.post(.dragUp(.zero), run: ticket, sink: sink))
        XCTAssertEqual(sink.destinations.count, 3)
    }
}
