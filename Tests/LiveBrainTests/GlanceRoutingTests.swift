import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

@MainActor final class GlanceRoutingTests: XCTestCase {
    private final class Sink: SystemPointerSink, @unchecked Sendable {
        let applicationPID: Int32?
        var focus: ApplicationFocus?
        @MainActor func prepareFocus() throws -> ApplicationFocus? { focus }
        init(_ applicationPID: Int32? = nil) { self.applicationPID = applicationPID }
        private let lock = NSLock()
        var pointerLocation: CGPoint?
        private var positions: [CGPoint] = []
        var path: [CGPoint] { lock.withLock { positions } }
        func positionPointer(at point: CGPoint) throws { lock.withLock { positions.append(point) } }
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
        try await streamedSelections(independent: false)
    }

    func testIndependentStreamUsesNewImagesAndAppWindowsEvenWithDesktopAlignmentEnabled() async throws {
        try await streamedSelections(independent: true)
    }

    private func streamedSelections(independent: Bool) async throws {
        let pid: Int32? = independent ? 42 : nil
        let sink = Sink(pid), desktop = FakeDesktop(), calls = Counter(), events = Collector()
        desktop.applicationPID = pid
        let document = try XCTUnwrap(desktop.windowList.first)
        let overlay = WindowStamp(id: 9, pid: 90, bounds: document.bounds, isOwn: false, layer: 30)
        let popup = WindowStamp(id: 3, pid: document.pid, bounds: CGRect(x: 48, y: 20, width: 140, height: 92),
                                isOwn: false, layer: 8)
        let overlays = independent ? [] : [overlay]
        desktop.windowList = overlays + [document]
        desktop.pointerWindowID = independent ? overlay.id : document.id
        desktop.targets = Array(repeating: LiveTarget(), count: 6)
        let signature = [UInt8](repeating: 80, count: Signature.columns * Signature.rows)
        let frames = FakeFrames(makeFrame(id: 1, signature: signature, applicationPID: pid))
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
            desktop.windowList = overlays + (floating ? [popup, document] : [document])
            desktop.pointerWindowID = independent ? overlay.id : (floating ? popup.id : document.id)
            let shade = UInt8(80 + 16 * count)
            let next = makeFrame(id: count + 1, fill: shade, signature: signature.map { _ in shade }, applicationPID: pid)
            frames.latest = LiveFrame(id: next.id, jpeg: next.jpeg, geometry: next.geometry, capturedAt: nowMs(),
                                      signature: next.signature, pixels: next.pixels, width: next.width, height: next.height)
        }, reader: { request, _, first, line in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertEqual(body.contains("Independent control."), independent)
            XCTAssertEqual(body.contains("In front: com.example.editor"), !independent)
            first()
            let index = calls.next() - 1
            line(index < replies.count ? replies[index] : "done")
        })
        brain.start()
        brain.submit("Select two different rows with the pointer.")
        let finished = await waitUntil(5) { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(finished && events.saidDone())
        let visiblePoints = events.events.filter { $0.kind == .command }.compactMap(\.point)
        XCTAssertEqual(visiblePoints.count, independent ? 0 : 6)
        XCTAssertEqual(events.events.filter { $0.kind == .request }.compactMap(\.frameID), Array(1...7))
        XCTAssertEqual(sink.destinations.map { $0?.window }, [1, 1, 1, 1, 3, 3])
        XCTAssertTrue(sink.destinations.allSatisfy { $0?.alignCursor == !independent && $0?.pid == 42 })
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 50, y: 10), count: 1), .move(CGPoint(x: 65, y: 34)),
                                      .click(CGPoint(x: 145, y: 62), count: 1), .click(CGPoint(x: 50, y: 10), count: 1),
                                      .move(CGPoint(x: 65, y: 34)), .click(CGPoint(x: 145, y: 88), count: 1)])
    }

    func testAppLocalFocusEndsAfterFinishEscapeAndSessionClosure() throws {
        let sink = Sink(42), entered = Counter(), left = Counter(), gate = LiveGate()
        sink.focus = ApplicationFocus(enter: { _ = entered.next() }, leave: { _ = left.next() })
        XCTAssertThrowsError(try gate.focusApplication(run: gate.ticket, sink: sink))
        for i in 1...3 {
            let task = gate.advance()
            XCTAssertTrue(gate.accept(task))
            XCTAssertTrue(try gate.focusApplication(run: task, sink: sink))
            XCTAssertFalse(try gate.focusApplication(run: task, sink: sink))
            XCTAssertEqual(entered.count, i)
            XCTAssertEqual(left.count, i - 1)
            switch i {
            case 1: gate.finish(task)
            case 2: XCTAssertNotNil(gate.takeOver(escape: true))
            default: gate.close()
            }
            gate.finish(task)
            XCTAssertEqual(left.count, i)
            XCTAssertThrowsError(try gate.focusApplication(run: task, sink: sink))
        }
        XCTAssertEqual(entered.count, 3)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testBackgroundFocusPreparationCannotOutrunACorrectionOrSpeech() throws {
        let sink = Sink(42), gate = LiveGate()
        let ticket = gate.ticket
        XCTAssertTrue(gate.accept(ticket))
        let held = gate.advance(held: true)
        sink.focus = ApplicationFocus(enter: { XCTFail("Focus changed during speech") }, leave: { XCTFail() })
        XCTAssertThrowsError(try gate.focusApplication(run: ticket, sink: sink))
        XCTAssertThrowsError(try gate.focusApplication(run: held, sink: sink))
        gate.close()
    }

    func testIndependentInputRequiresMatchingCaptureTargetAndSink() async throws {
        let frame = makeFrame(id: 1, applicationPID: 42)
        let desktop = FakeDesktop(), gate = LiveGate()
        desktop.applicationPID = 42
        let frames = FakeFrames(frame)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList, front: 42)
        let click = try Step(line: "menu 60 30 click"), key = try Step(line: "key return")
        for incompatible in [Sink(), Sink(77)] {
            let executor = Executor(sink: incompatible, gate: gate, desktop: desktop, frames: frames)
            for step in [click, key] {
                let outcome = await executor.perform(step, context)
                guard case .refused(_, _, .windowChanged, _) = outcome else { return XCTFail() }
            }
            XCTAssertTrue(incompatible.actions.isEmpty)
        }
        let sink = Sink(42), executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        frames.latest = makeFrame(id: 2)
        for step in [click, key] {
            let outcome = await executor.perform(step, context)
            guard case .refused(_, _, .windowChanged, _) = outcome else { return XCTFail() }
        }
        frames.latest = frame
        desktop.onTarget = { desktop.front = nil }
        let gone = await executor.perform(click, context)
        guard case .refused(_, _, .windowChanged, _) = gone else { return XCTFail() }
        desktop.onTarget = nil
        desktop.front = (42, "com.apple.passwords")
        let blocked = await executor.perform(key, context)
        guard case .refused(_, _, .blockedApp, _) = blocked else { return XCTFail() }
        desktop.front = (42, "com.example.editor")
        desktop.secureInput = true
        let secure = await executor.perform(click, context)
        guard case .refused(_, _, .secureField, _) = secure else { return XCTFail() }
        desktop.secureInput = false
        desktop.focused = known("", isPassword: true)
        let password = await executor.perform(key, context)
        guard case .refused(_, _, .secureField, _) = password else { return XCTFail() }
        desktop.focused = known("", pid: 77)
        let wrong = await executor.perform(key, context)
        guard case .refused(_, _, .focusChanged, _) = wrong else { return XCTFail() }
        desktop.focused = known("", role: "AXTextField")
        desktop.focusedWindowFrame = desktop.displayRect.offsetBy(dx: -200, dy: 0)
        let otherScreen = await executor.perform(key, context)
        guard case .refused(_, _, .focusChanged, _) = otherScreen else { return XCTFail() }
        XCTAssertTrue(sink.actions.isEmpty)
        desktop.focusedWindowFrame = desktop.displayRect
        let inScope = await executor.perform(key, context)
        XCTAssertTrue(inScope.ran)
    }

    func testIndependentInputRejectsBlankSpaceAndForeignElements() async throws {
        let frame = makeFrame(id: 1, applicationPID: 42)
        let desktop = FakeDesktop(), gate = LiveGate(), sink = Sink(42)
        desktop.applicationPID = 42
        desktop.windowList = [WindowStamp(id: 10, pid: 42, bounds: CGRect(x: 20, y: 20, width: 120, height: 80), isOwn: false)]
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList, front: 42)
        desktop.targets = [LiveTarget(), known("Other", pid: 77), known("", isPassword: true)]
        for command in ["menu 10 10 click", "menu 40 30 hover", "menu 50 30 click"] {
            let outcome = await executor.perform(try Step(line: command), context)
            XCTAssertFalse(outcome.ran)
        }
        XCTAssertTrue(sink.actions.isEmpty)
        desktop.focused = known("", role: "AXTextField")
        let result = await executor.perform(try Step(line: "type abc"), context)
        XCTAssertTrue(result.ran)
        XCTAssertEqual(sink.actions, [.text("abc")])
    }

    func testIndependentSessionDoesNotOfferOrTakeDesktopLaunchShortcuts() async throws {
        let desktop = FakeDesktop(), sink = Sink(42), server = FakeServer()
        desktop.applicationPID = 42
        server.reply = { request, _ in request.answer(["done"]) }
        var options = LiveOptions()
        options.liveMode = true
        options.adaptiveReasoning = true
        let brain = LiveBrain(options: options, key: PlanAccess.reference,
                              frames: FakeFrames(makeFrame(id: 1, applicationPID: 42)),
                              desktop: desktop, sink: sink, log: nil, onEvent: { _ in },
                              reader: { _, _, _, _ in throw Rejection.invalid }, connect: { try server.connect() })
        brain.start()
        defer { brain.shutdown() }
        brain.hear(text: "Open Safari", sent: Sent(at: nowMs(), waitMs: 40, focusReady: true))
        let finished = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(finished)
        XCTAssertTrue(desktop.opened.isEmpty && desktop.sites.isEmpty && sink.actions.isEmpty)
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        let instructions = try XCTUnwrap(request.body["instructions"] as? String)
        XCTAssertFalse(instructions.contains("open_app NAME on the first line"))
        XCTAssertTrue(instructions.contains("plan_task alone"))
    }

    func testIndependentSessionNeverSendsAnUnfilteredScreenToTheReader() async {
        let desktop = FakeDesktop(), calls = Counter(), sink = Sink(42)
        desktop.applicationPID = 42
        let brain = LiveBrain(options: LiveOptions(), key: "offline", frames: FakeFrames(makeFrame(id: 1)),
                              desktop: desktop, sink: sink, log: nil, onEvent: { _ in },
                              reader: { _, _, first, line in _ = calls.next(); first(); line("done") })
        brain.start()
        brain.submit("Inspect the window.")
        let ended = await waitUntil { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(ended)
        XCTAssertEqual(calls.count, 0)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testIndependentSessionCannotReuseAPictureFromBeforeLocalFocus() async {
        final class Frozen: LiveFrameSource {
            let latest: LiveFrame? = makeFrame(id: 1, applicationPID: 42)
            var checkedAt: Double { latest?.capturedAt ?? 0 }
        }
        let desktop = FakeDesktop(), events = Collector(), sink = Sink(42)
        let entered = Counter(), left = Counter(), calls = Counter()
        desktop.applicationPID = 42
        sink.focus = ApplicationFocus(enter: { _ = entered.next() }, leave: { _ = left.next() })
        let brain = LiveBrain(options: LiveOptions(), key: "offline", frames: Frozen(),
                              desktop: desktop, sink: sink, log: nil, onEvent: { events.add($0) },
                              reader: { _, _, first, line in _ = calls.next(); first(); line("done") })
        brain.start()
        brain.submit("Inspect the menu.")
        let ended = await waitUntil { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(ended)
        XCTAssertEqual(entered.count, 1)
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(calls.count, 0)
        XCTAssertTrue(events.events.contains { $0.reason == .streamStalled })
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testLostIndependentPopupDropsItsChildAndRequestsAFreshLook() async throws {
        let sink = Sink(42), desktop = FakeDesktop(), calls = Counter(), events = Collector()
        desktop.applicationPID = 42
        let document = try XCTUnwrap(desktop.windowList.first)
        let popup = WindowStamp(id: 5, pid: 42, bounds: CGRect(x: 40, y: 20, width: 90, height: 80),
                                isOwn: false, layer: 101)
        desktop.windowList = [popup, document]
        desktop.targets = [LiveTarget()]
        let signature = [UInt8](repeating: 80, count: Signature.rows * Signature.columns)
        let frames = FakeFrames(makeFrame(id: 1, signature: signature, applicationPID: 42))
        var options = LiveOptions()
        options.liveMode = true
        let brain = LiveBrain(options: options, key: "offline", frames: frames, desktop: desktop, sink: sink,
                              log: nil, onEvent: { event in
            events.add(event)
            if event.kind == .posted {
                desktop.windowList = [document]
                frames.latest = makeFrame(id: 2, signature: signature, applicationPID: 42)
            }
        }, reader: { request, _, first, line in
            first()
            if calls.next() == 1 {
                line("menu 65 45 hover")
                line("menu 150 65 click")
            } else {
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                XCTAssertTrue(body.contains("Discard the old row coordinates"))
                line("done")
            }
        })
        brain.start()
        brain.submit("Use the menu.")
        let finished = await waitUntil { !brain.isTaskOpen }
        brain.shutdown()
        XCTAssertTrue(finished)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(sink.actions, [.move(CGPoint(x: 65, y: 45))])
        XCTAssertEqual(sink.destinations.compactMap { $0?.window }, [popup.id])
    }

    func testIndependentMenuRetryCannotChangeToDestructiveGesture() async throws {
        let sink = Sink(42), desktop = FakeDesktop(), gate = LiveGate()
        desktop.applicationPID = 42
        let frame = makeFrame(id: 1, applicationPID: 42)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame))
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: 42, retryingMenu: true)
        for line in ["hold 70 35", "drag 70 35 80 45", "click 70 35 double"] {
            let outcome = await executor.perform(try Step(line: line), context)
            guard case .refused(_, _, .windowChanged, _) = outcome else { return XCTFail() }
        }
        XCTAssertTrue(sink.actions.isEmpty)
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

    func testPointerSpeedChangesDurationWithoutChangingTheCurve() throws {
        let display = CGRect(x: 0, y: 0, width: 200, height: 120)
        func path(_ speed: Double) throws -> PointerGlide {
            try XCTUnwrap(PointerGlide(from: .zero, to: CGPoint(x: 100, y: 0), display: display,
                                       speed: speed, bend: 0.2))
        }
        let normal = try path(CompatibilitySettings.defaultPointerSpeed)
        XCTAssertEqual(normal.durationMs, 77)
        XCTAssertEqual(try path(.nan).durationMs, normal.durationMs)
        XCTAssertEqual(try path(0).durationMs, 770)
        XCTAssertEqual(try path(10).durationMs, 770)
        XCTAssertEqual(try path(50).durationMs, 154)
        XCTAssertEqual(try path(999).durationMs, 38.5)
        XCTAssertEqual(try path(150).point(at: 0.5), normal.point(at: 0.5))
    }

    func testPointerSpeedIsReadPerGlideWithNoWallClockDelay() async throws {
        let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop(), frame = makeFrame(id: 1)
        let reads = Counter()
        sink.pointerLocation = CGPoint(x: 10, y: 40)
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                humanizeInput: true, pointerSpeed: { reads.next() == 1 ? 10 : 200 },
                                typingDelayScale: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList, front: 42)
        for (line, ticks) in [("click 110 40", 97), ("click 110 40 right", 5)] {
            let before = sink.path.count
            let outcome = await executor.perform(try Step(line: line), context)
            XCTAssertTrue(outcome.ran)
            XCTAssertEqual(sink.path.count - before, ticks)
            XCTAssertEqual(sink.path.last, CGPoint(x: 110, y: 40))
        }
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(sink.actions.count, 2)
    }

    func testPointerGlideBendsBothWaysAndStaysOnScreen() throws {
        let display = CGRect(x: 0, y: 0, width: 200, height: 120)
        let start = CGPoint(x: 10, y: 60), end = CGPoint(x: 190, y: 60)
        XCTAssertNil(PointerGlide(from: start, to: start, display: display))
        for bend: CGFloat in [-0.2, 0.2] {
            let path = try XCTUnwrap(PointerGlide(from: start, to: end, display: display, bend: bend))
            XCTAssertEqual(path.point(at: 0), start)
            XCTAssertEqual(path.point(at: 1), end)
            XCTAssertEqual(path.point(at: 0.5).y, 60 + 90 * bend, accuracy: 0.001)
            let edge = try XCTUnwrap(PointerGlide(from: .zero, to: CGPoint(x: 180, y: 0),
                                                  display: display, bend: bend))
            XCTAssertGreaterThan(edge.point(at: 0.5).y, 0)
            for i in 0...100 { XCTAssertTrue(display.contains(edge.point(at: CGFloat(i) / 100))) }
        }
    }

    func testGlideEndsAtTargetOnceAndRechecksBeforeClicking() async throws {
        for mode in ["double", "stop", "changed"] {
            let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop(), frame = makeFrame(id: 1)
            sink.pointerLocation = CGPoint(x: 10, y: 40)
            let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                    humanizeInput: true, typingDelayScale: 0)
            let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList, front: 42)
            if mode == "stop" {
                executor.checkUser = { if !sink.path.isEmpty { gate.advance(stop: true) } }
            }
            if mode == "changed" { desktop.targets = [known("First"), known("Second")] }
            let step = try Step(line: mode == "double" ? "click 150 40 double" : "click 150 40 right")
            let outcome = await executor.perform(step, context)
            XCTAssertFalse(sink.path.isEmpty)
            XCTAssertEqual(outcome.ran, mode == "double")
            let end = CGPoint(x: 150, y: 40)
            if mode == "double" {
                XCTAssertEqual(sink.path.last, end)
                XCTAssertEqual(sink.path.filter { $0 == end }.count, 1)
                XCTAssertEqual(sink.actions, [.click(end, count: 1), .click(end, count: 2)])
            } else {
                XCTAssertTrue(sink.actions.isEmpty)
                if mode == "stop" { XCTAssertEqual(sink.path.count, 1) }
                else { XCTAssertEqual(sink.path.last, end) }
            }
        }
    }

    func testPacedDesktopClicksUseSystemPointerEvenWithMenuAlignmentOff() async throws {
        let sink = Sink(), gate = LiveGate(), desktop = FakeDesktop(), frame = makeFrame(id: 1)
        desktop.pointerWindowID = desktop.windowList.first?.id
        let executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(frame),
                                humanizeInput: true, typingDelayScale: 0)
        let context = StepContext(run: gate.ticket, turn: 1, frame: frame, windows: desktop.windowList,
                                  front: 42, alignMenuPointer: false)
        for line in ["click 80 40", "click 80 40 right", "click 80 40 double", "move 80 40", "scroll 80 40 down 3"] {
            desktop.targets = [LiveTarget(), LiveTarget()]
            let outcome = await executor.perform(try Step(line: line), context)
            XCTAssertTrue(outcome.ran, line)
        }
        XCTAssertEqual(sink.destinations.map { $0?.alignCursor }, [true, true, true, true, false, false])
        desktop.pointerWindowID = 999
        let refused = await executor.perform(try Step(line: "click 80 40"), context)
        XCTAssertFalse(refused.ran)
        XCTAssertEqual(sink.actions.count, 6)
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
