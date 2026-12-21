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

    func testPointerHitThroughOverlayTracksTheDocumentThenItsPopup() async throws {
        let sink = Sink(), desktop = FakeDesktop(), gate = LiveGate(), frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let document = try XCTUnwrap(desktop.windowList.first)
        let overlay = WindowStamp(id: 9, pid: 90, bounds: document.bounds, isOwn: false, layer: 30)
        let popup = WindowStamp(id: 3, pid: document.pid, bounds: CGRect(x: 50, y: 20, width: 80, height: 85),
                                isOwn: false, layer: 8)
        desktop.windowList = [overlay, document]
        let step = try Step(line: "menu 60 30 click")
        var context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: document.pid, alignMenuPointer: true)
        desktop.pointerWindowID = document.id
        let opener = await executor.perform(step, context)
        XCTAssertTrue(opener.ran)
        let menu = try XCTUnwrap(MenuTransition(step: step, native: false, live: true, holding: false, before: frame,
                                                input: 2, pid: document.pid, windows: context.windows))
        desktop.windowList = [overlay, popup, document]
        desktop.pointerWindowID = popup.id
        // A new popup under the same overlay must invalidate the old picture.
        let stale = await executor.perform(step, context)
        guard case .refused(_, _, .windowChanged, _) = stale else { return XCTFail("Clicked a newly opened popup") }
        context = StepContext(run: gate.ticket, turn: 2, frame: frame, windows: desktop.windowList,
                              front: document.pid, alignMenuPointer: true)
        desktop.targets = [LiveTarget(), LiveTarget()]
        let hovered = await executor.perform(try Step(line: "menu 80 45 hover"), context)
        XCTAssertTrue(hovered.ran)
        context.followingMenu = menu.covers(CGPoint(x: 90, y: 65), in: context.windows)
        XCTAssertTrue(context.followingMenu)
        let selected = await executor.perform(try Step(line: "click 90 65"), context)
        XCTAssertTrue(selected.ran)
        XCTAssertEqual(sink.destinations.map { $0?.window }, [document.id, popup.id, popup.id])
        XCTAssertEqual(sink.destinations.map { $0?.alignCursor }, [true, true, true])
        XCTAssertEqual(sink.destinations.compactMap { $0 }.last?.origin, popup.bounds.origin)
        desktop.pointerWindowID = overlay.id
        let intercepted = await executor.perform(try Step(line: "click 90 65"), context)
        guard case .refused("pointer_window", _, .windowChanged, _) = intercepted else { return XCTFail() }
        XCTAssertEqual(sink.destinations.count, 3)
    }

    func testStreamedSelectionsCanReopenTheSameMenuAfterProgress() async throws {
        let sink = Sink(), desktop = FakeDesktop(), calls = Counter(), events = Collector()
        let document = try XCTUnwrap(desktop.windowList.first)
        let overlay = WindowStamp(id: 9, pid: 90, bounds: document.bounds, isOwn: false, layer: 30)
        let popup = WindowStamp(id: 3, pid: document.pid, bounds: CGRect(x: 48, y: 20, width: 140, height: 92),
                                isOwn: false, layer: 8)
        desktop.windowList = [overlay, document]
        desktop.pointerWindowID = document.id
        desktop.targets = Array(repeating: LiveTarget(), count: 6)
        let signature = [UInt8](repeating: 80, count: Signature.columns * Signature.rows)
        let frames = FakeFrames(makeFrame(id: 1, signature: signature))
        var options = LiveOptions()
        options.liveMode = true
        options.alignMenuPointer = true
        let replies = ["menu 50 10 click", "menu 65 34 hover", "menu 145 62 click",
                       "menu 50 10 click", "menu 65 34 hover", "click 145 88", "done"]
        let brain = LiveBrain(options: options, key: "offline", frames: frames, desktop: desktop, sink: sink,
                              log: nil, onEvent: { event in
            events.add(event)
            guard event.kind == .posted else { return }
            let count = sink.actions.count
            // The first menu is drawn in the document. The second has a separate popup.
            let floating = count == 4 || count == 5
            desktop.windowList = floating ? [overlay, popup, document] : [overlay, document]
            desktop.pointerWindowID = floating ? popup.id : document.id
            let shade = UInt8(80 + 16 * count)
            let next = makeFrame(id: count + 1, fill: shade, signature: signature.map { _ in shade })
            frames.latest = LiveFrame(id: next.id, jpeg: next.jpeg, geometry: next.geometry, capturedAt: nowMs(),
                                      signature: next.signature, pixels: next.pixels, width: next.width, height: next.height)
        }, reader: { _, _, first, line in
            first()
            let index = calls.next() - 1
            line(index < replies.count ? replies[index] : "done")
        })
        brain.start()
        brain.submit("Select two different rows with the pointer.")
        let finished = await waitUntil(5) { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(finished && events.saidDone())
        XCTAssertEqual(events.events.filter { $0.kind == .request }.compactMap(\.frameID), Array(1...7))
        XCTAssertEqual(sink.destinations.map { $0?.window }, [1, 1, 1, 1, 3, 3])
        XCTAssertTrue(sink.destinations.allSatisfy { $0?.alignCursor == true })
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 50, y: 10), count: 1), .move(CGPoint(x: 65, y: 34)),
                                      .click(CGPoint(x: 145, y: 62), count: 1), .click(CGPoint(x: 50, y: 10), count: 1),
                                      .move(CGPoint(x: 65, y: 34)), .click(CGPoint(x: 145, y: 88), count: 1)])
    }

    func testPopupAppearingDuringAccessibilityLookupNeverReceivesTheOldClick() async throws {
        let sink = Sink(), desktop = FakeDesktop(), gate = LiveGate(), frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let overlay = WindowStamp(id: 9, pid: 90, bounds: desktop.display(), isOwn: false, layer: 30)
        let popup = WindowStamp(id: 3, pid: 42, bounds: desktop.display(), isOwn: false, layer: 8)
        desktop.windowList.insert(overlay, at: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: 42, alignMenuPointer: true)
        desktop.onTarget = { [weak desktop] in
            desktop?.windowList.insert(popup, at: 1)
            desktop?.pointerWindowID = popup.id
        }
        let outcome = await executor.perform(try Step(line: "menu 60 30 click"), context)
        guard case .refused("window_changed", _, .windowChanged, _) = outcome else { return XCTFail() }
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testMenuHitCannotCrossAnOpaqueWindowOrIgnoreConflictingOwners() async throws {
        let sink = Sink(), desktop = FakeDesktop(), gate = LiveGate(), frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let document = try XCTUnwrap(desktop.windowList.first)
        let overlay = WindowStamp(id: 9, pid: 90, bounds: document.bounds, isOwn: false, layer: 8)
        let behind = WindowStamp(id: 2, pid: document.pid, bounds: document.bounds, isOwn: false)
        desktop.windowList = [overlay, document, behind]
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: document.pid, alignMenuPointer: true)
        let step = try Step(line: "menu 60 30 click")
        for number in [nil, 0, -1, 1000, overlay.id, behind.id, document.id] {
            desktop.pointerWindowID = number
            desktop.targets = [number == document.id ? known("", pid: overlay.pid) : known("")]
            let outcome = await executor.perform(step, context)
            guard case .refused(_, _, .windowChanged, _) = outcome else { return XCTFail("Unexpected recipient") }
        }
        desktop.bundles[overlay.pid] = "com.1password.1password"
        let blocked = await executor.perform(step, context)
        guard case .refused(_, _, .blockedApp, _) = blocked else { return XCTFail("Ignored blocked panel") }
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testSystemMenuBarRequiresAnExactHitAndForegroundAccessibilityAncestry() async throws {
        let sink = Sink(), desktop = FakeDesktop(), gate = LiveGate(), frame = makeFrame(id: 1)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let bar = ElementRef(pid: 42, role: "AXMenuBar", object: NSObject())
        let item = known("Options", role: "AXMenuBarItem", parents: [bar])
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        func attempt(_ target: LiveTarget, hit: Int = 8, owner: String = "Window Server",
                     layer: Int? = nil, width: Int = 200) async throws -> Bool {
            desktop.windowList = WindowList.parse([[
                "kCGWindowNumber": 8, "kCGWindowOwnerPID": Int32(88), "kCGWindowOwnerName": owner,
                "kCGWindowLayer": layer ?? level,
                "kCGWindowBounds": ["X": 0, "Y": 0, "Width": width, "Height": 16]
            ]], ownPID: 99, allLayers: true)
            desktop.pointerWindowID = hit
            desktop.targets = [target]
            let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                      front: 42, alignMenuPointer: true)
            let result = await executor.perform(try Step(line: "click 70 8"), context)
            return result.ran
        }
        let opened = try await attempt(item)
        XCTAssertTrue(opened)
        let rejected = try await [
            attempt(item, hit: 0), attempt(item, hit: 9), attempt(item, owner: "Example"), attempt(item, layer: level + 1),
            attempt(item, width: 150), attempt(known("Options", role: "AXMenuBarItem")),
            attempt(known("Options", role: "AXMenuItem", parents: [bar])),
            attempt(known("Options", role: "AXMenuBarItem", pid: 17, parents: [bar]))
        ]
        XCTAssertFalse(rejected.contains(true))
        var expected = PointerDestination(pid: 42, window: 8, origin: .zero)
        expected.alignCursor = true
        XCTAssertEqual(sink.destinations, [expected])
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
        let noOwner = StepContext(run: gate.ticket, turn: 2, frame: frame, windows: desktop.windowList,
                                  front: nil, alignMenuPointer: true)
        let uncertain = await executor.perform(try Step(line: "menu 70 20 click"), noOwner)
        XCTAssertFalse(uncertain.ran)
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

    func testBackgroundMoveAndRightClickStayDirectedButNeverSubstituteForMenuInput() async throws {
        let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop(), frame = makeFrame(id: 1)
        let background = WindowStamp(id: 23, pid: 91, bounds: desktop.display(), isOwn: false)
        desktop.windowList = [background]
        desktop.pointerWindowID = background.id
        desktop.targets = Array(repeating: LiveTarget(), count: 4)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: 42, alignMenuPointer: true)
        for line in ["move 80 40", "click 80 40 right", "menu 80 40 hover", "menu 80 40 right"] {
            let outcome = await executor.perform(try Step(line: line), context)
            XCTAssertEqual(outcome.ran, !line.hasPrefix("menu"))
        }
        let direct = PointerDestination(pid: background.pid, window: background.id, origin: background.bounds.origin)
        XCTAssertEqual(sink.destinations, [direct, direct])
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
