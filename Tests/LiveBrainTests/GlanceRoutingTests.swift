import SkySteerCore
import XCTest
@testable import LiveBrain

@MainActor final class GlanceRoutingTests: XCTestCase {
    private final class Sink: PreparedInputSink, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [PointerDestination?] = []
        private var recorded: [InputAction] = []
        var actions: [InputAction] { lock.withLock { recorded } }
        var destinations: [PointerDestination?] { lock.withLock { sent } }
        func checkListening() throws {}
        func perform(_ action: InputAction) throws { XCTFail("Bypassed preparation") }
        func prepare(_ action: InputAction, destination: PointerDestination?) throws -> @Sendable () throws -> Void {
            { [self] in lock.withLock { sent.append(destination); recorded.append(action) } }
        }
    }

    private final class Capsule: LiveCapsule {
        var windowID: Int? { nil }
        var actions: [InputAction] = []
        func moveAside() {}
        func pointerPosted(_ action: InputAction) { actions.append(action) }
    }

    func testScaledMenuOpenerHoverAndSelectionUseGlobalPointsAcrossPopupWindows() async throws {
        let sink = Sink(), desktop = FakeDesktop(), gate = LiveGate()
        let display = CGRect(x: -1500, y: 25, width: 1500, height: 900)
        let geometry = LiveGeometry(display: display, longEdge: 1000)
        desktop.displayRect = display
        desktop.windowList = [WindowStamp(id: 10, pid: 42, bounds: display, isOwn: false)]
        let frame = LiveFrame(id: 1, jpeg: Data(), geometry: geometry, capturedAt: nowMs())
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let commands = ["menu 200 40 click", "menu 230 80 hover", "menu 350 120 click"]
        for (index, line) in commands.enumerated() {
            if index > 0 {
                let bounds = CGRect(x: -1300 + 120 * index, y: 110, width: 220, height: 240)
                desktop.windowList.insert(WindowStamp(id: 10 + index, pid: 42, bounds: bounds, isOwn: false, layer: 101), at: 0)
            }
            desktop.targets = [LiveTarget()]
            let context = StepContext(run: gate.ticket, turn: index + 1, frame: frame,
                                      windows: desktop.windowList, front: 42, alignMenuPointer: true)
            let outcome = await executor.perform(try Step(line: line), context)
            XCTAssertTrue(outcome.ran)
            XCTAssertTrue(executor.systemPointer)
        }
        XCTAssertEqual(sink.destinations.map { $0?.window }, [10, 11, 12])
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: -1200, y: 85), count: 1),
                                      .move(CGPoint(x: -1155, y: 145)),
                                      .click(CGPoint(x: -975, y: 205), count: 1)])
        XCTAssertNil(geometry.point(1000, 50))
        XCTAssertNil(LiveGeometry(display: .zero, pixels: geometry.pixels).point(20, 20))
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
        let changed = await executor.perform(try Step(line: "menu 70 20 click"), context)
        XCTAssertFalse(changed.ran)
        XCTAssertEqual(sink.destinations.map { $0?.alignCursor }, [true, true, false, true, false])
        desktop.front = (42, "com.example.editor")
        desktop.targets = [known("Secret", role: "AXTextField", isPassword: true)]
        let blocked = await executor.perform(try Step(line: "menu 70 20 hover"), context)
        XCTAssertFalse(blocked.ran)
        gate.advance(stop: true)
        let stopped = await executor.perform(try Step(line: "menu 70 20 hover"), context)
        XCTAssertFalse(stopped.ran)
        XCTAssertEqual(sink.destinations.count, 5)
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

    func testPaletteSurvivesTypingAndInspectionButNotSelectionOrDismissal() async {
        let sink = Sink(), desktop = FakeDesktop(), calls = Counter()
        desktop.focused = known("", role: "AXGroup")
        desktop.targets = Array(repeating: LiveTarget(), count: 5)
        var options = LiveOptions()
        options.liveMode = true
        options.alignMenuPointer = true
        options.settle = 10
        let replies = [["move 80 60", "key f6"], ["type sample", "inspect"], ["inspect"],
                       ["click 100 88"], ["click 105 110"], ["move 30 50", "key f5", "type test"],
                       ["key escape"], ["click 40 80"], ["done"]]
        let brain = LiveBrain(options: options, key: "offline", frames: FakeFrames(makeFrame(id: 1)),
                              desktop: desktop, sink: sink, log: nil, onEvent: { _ in }, reader: { _, _, first, line in
            first()
            let n = calls.next()
            for item in n <= replies.count ? replies[n - 1] : ["done"] { line(item) }
        })
        brain.start()
        brain.submit("Choose an item")
        let finished = await waitUntil { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(finished)
        XCTAssertEqual(sink.destinations.compactMap { $0?.alignCursor }, [true, true, false, true, false])
    }

    func testMenuContextIsScopedToTheAppDocumentAndDisplay() throws {
        let frame = makeFrame(id: 1), desktop = FakeDesktop()
        let menu = try XCTUnwrap(MenuTransition(step: try Step(line: "menu 30 25 click"), native: false,
            live: true, holding: false, before: frame, input: 2, pid: 42, windows: desktop.windows()))
        let other = WindowStamp(id: 7, pid: 42, bounds: desktop.display(), isOwn: false)
        XCTAssertNil(menu.continuing(pid: 42, windows: [other], geometry: frame.geometry))
        XCTAssertNil(menu.continuing(pid: 77, windows: desktop.windows(), geometry: frame.geometry))
        XCTAssertNil(menu.continuing(pid: 42, windows: desktop.windows(), geometry: .init(display: .zero, pixels: .zero)))
        XCTAssertFalse(menu.covers(CGPoint(x: 40, y: 60), in: [other]))
        var current: MenuTransition? = menu
        for _ in 0..<5 { current = current?.continuing(pid: 42, windows: desktop.windows(), geometry: frame.geometry) }
        XCTAssertNil(current)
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
