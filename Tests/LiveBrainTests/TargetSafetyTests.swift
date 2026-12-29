import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// What Execute may assume about a target it cannot fully read, and where typed text may go.
@MainActor final class TargetSafetyTests: XCTestCase {
    private var desktop: FakeDesktop!
    private var sink: RecordingSink!
    private var gate: LiveGate!
    private var executor: Executor!
    private var turn = 1

    override func setUp() async throws {
        desktop = FakeDesktop()
        turn = 1
        use(RecordingSink())
    }

    private func use(_ sink: RecordingSink) {
        self.sink = sink
        gate = LiveGate()
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(makeFrame(id: 1)))
    }

    @discardableResult
    private func perform(_ line: String, windows: [WindowStamp]? = nil) async throws -> Rejection? {
        let context = StepContext(run: gate.ticket, turn: turn, frame: makeFrame(id: 1), windows: windows ?? desktop.windowList,
                                  front: desktop.front?.pid, focus: desktop.focused.element)
        let outcome = await executor.perform(try Step(line: line), context)
        if case .refused(_, _, let reason, _) = outcome { return reason }
        return nil
    }

    private func field(_ name: String = "") -> LiveTarget { known(name, role: "AXTextField") }
    private func popup(layer: Int, pid: Int32 = 90) -> WindowStamp {
        WindowStamp(id: 70, pid: pid, bounds: CGRect(x: 60, y: 30, width: 90, height: 60), isOwn: pid == getpid(), layer: layer)
    }

    // MARK: Reading the target

    func testUnlabeledCanvasThatCanBeReadIsClicked() async throws {
        desktop.targets = [known("", role: "AXGroup")]
        let refused = try await perform("click 100 60")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testATargetNobodyCanReadIsActedOn() async throws {
        desktop.targets = [LiveTarget()]
        let click = try await perform("click 100 60")
        XCTAssertNil(click)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
        XCTAssertTrue(executor.unreadable)
        desktop.targets = [known("", role: "AXCell"), LiveTarget()]
        let drag = try await perform("drag 10 10 150 90")
        XCTAssertNil(drag, "either end of a drag")
        XCTAssertTrue(executor.unreadable)
        // No window at the point either, as on the desktop.
        desktop.windowList = []
        desktop.targets = [LiveTarget()]
        let bare = try await perform("click 100 60")
        XCTAssertNil(bare)
        desktop.targets = [known("Open")]
        try await perform("click 100 60")
        XCTAssertFalse(executor.unreadable, "said of the latest command only")
    }

    func testAnUnreadableTargetStillAnswersToTheOtherChecks() async throws {
        desktop.targets = [LiveTarget()]
        let before = desktop.windowList
        desktop.windowList.insert(popup(layer: 8), at: 0)
        let moved = try await perform("click 100 60", windows: before)
        XCTAssertEqual(moved, .windowChanged)
        desktop.windowList = before
        desktop.bundles[42] = "com.1password.1password"
        let blocked = try await perform("click 100 60")
        XCTAssertEqual(blocked, .blockedApp)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testTypingGoesOnWhenTheFocusCannotBeRead() async throws {
        desktop.targets = [LiveTarget()]
        desktop.focused = LiveTarget()
        for line in ["click 100 60", "type hello", "key return"] {
            let refused = try await perform(line)
            XCTAssertNil(refused, line)
            XCTAssertTrue(executor.unreadable, line)
        }
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1), .text("hello"), .key(KeyChord("return")!)])
        desktop.secureInput = true
        let secret = try await perform("type hunter2")
        XCTAssertEqual(secret, .secureField, "secure input says what Accessibility cannot")
        XCTAssertEqual(sink.actions.count, 3)
    }

    func testAnAppThatShowsItsTreeLateIsReadBeforeTyping() async throws {
        desktop.focused = LiveTarget()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.desktop.focused = known("", role: "AXTextField", isPassword: true)
        }
        let refused = try await perform("type hunter2")
        XCTAssertEqual(refused, .secureField)
        XCTAssertEqual(desktop.woken, [42], "the app in front is asked to show its tree, whatever it is built with")
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testAFieldThatBecameReadableSinceThePictureTakesTheText() async throws {
        desktop.focused = LiveTarget()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.desktop.focused = self.field()
        }
        let typed = try await perform("type hello")
        XCTAssertNil(typed, "unreadable then and readable now is no change of focus")
        XCTAssertEqual(sink.actions, [.text("hello")])
    }

    func testAKeyIsHeldBackWhenItsReadableFieldIsGone() async throws {
        desktop.focused = field()
        let planned = try await reply(["type hello"]) { _ in self.desktop.focused = LiveTarget() }
        XCTAssertEqual(planned, [.focusChanged])
        XCTAssertTrue(sink.actions.isEmpty)
        desktop.focused = field()
        let later = try await reply(["key cmd+a", "type hello"]) { if $0 == 1 { self.desktop.focused = LiveTarget() } }
        XCTAssertEqual(later, [nil, .focusChanged])
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+a")!)])
    }

    func testALateTreeHasItsFullTimeAfterSkySteersPanelLetsGo() async throws {
        desktop.focused = LiveTarget()
        desktop.ownsKeyboard = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.desktop.ownsKeyboard = false
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.desktop.focused = known("", role: "AXTextField", isPassword: true)
        }
        let refused = try await perform("type hunter2")
        XCTAssertEqual(refused, .secureField)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testStopDuringEitherWaitSendsNothing() async throws {
        func typeThenStop() async throws -> Rejection? {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                self.gate.advance(stop: true)
            }
            return try await perform("type hello")
        }
        desktop.focused = LiveTarget()
        let tree = try await typeThenStop()
        XCTAssertEqual(tree, .superseded)
        XCTAssertTrue(sink.actions.isEmpty)
        desktop.targets = [LiveTarget()]
        try await perform("click 100 60")
        let focus = try await typeThenStop()
        XCTAssertEqual(focus, .superseded)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
    }

    func testTypingAfterAClickOnSomethingUnreadableWaitsForTheKeyboardToMove() async throws {
        let old = field("Old"), new = field("New")
        desktop.focused = old
        desktop.targets = [LiveTarget()]
        try await perform("click 100 60")
        let move = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(self.sink.actions.count, 1, "only the click so far")
            self.desktop.focused = new
        }
        let typed = try await perform("type hello world")
        await move.value
        XCTAssertNil(typed, "the text would be cut off if it began in the old field")
        // The field may have had the keyboard all along.
        turn += 1
        desktop.targets = [LiveTarget()]
        try await perform("click 100 60")
        let same = try await perform("type hello")
        XCTAssertNil(same)
    }

    func testAClickThatLeavesTheFieldUnreadableWakesTheAppWhileWaiting() async throws {
        let search = field("Search")
        desktop.targets = [search]
        try await perform("click 100 60")
        desktop.focused = LiveTarget()
        _ = try await perform("type hello")
        XCTAssertTrue(desktop.woken.contains(42))
        // Once the tree is up, the same field takes the text.
        desktop.woken = []
        desktop.focused = search
        let typed = try await perform("type hello")
        XCTAssertNil(typed)
        XCTAssertEqual(desktop.woken, [], "a readable field wakes nothing")
    }

    func testPopupAboveNormalWindowsThatOpenedSinceTheFrameIsRefused() async throws {
        let before = desktop.windowList
        desktop.windowList.insert(popup(layer: 8), at: 0)
        let refused = try await perform("click 100 60", windows: before)
        XCTAssertEqual(refused, .windowChanged)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testPopupTheModelAlreadySawCanBeClicked() async throws {
        desktop.windowList.insert(popup(layer: 101), at: 0)
        let refused = try await perform("click 100 60")
        XCTAssertNil(refused)
    }

    func testPanelOfABlockedAppIsRefusedAtAnyLayer() async throws {
        desktop.windowList.insert(popup(layer: 3), at: 0)
        desktop.bundles[90] = "com.1password.1password"
        let refused = try await perform("click 100 60")
        XCTAssertEqual(refused, .blockedApp)
    }

    func testOwnPanelAtEitherEndOfADragIsRefused() async throws {
        desktop.windowList.insert(popup(layer: 25, pid: getpid()), at: 0)
        let refused = try await perform("drag 10 10 100 60")
        XCTAssertEqual(refused, .ownWindow)
    }

    // Geometry from a real run: settings behind the browser, the capsule above it, a click at (710, 529).
    func testOwnWindowBlocksOnlyWhereItIsInFront() async throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let browser = WindowStamp(id: 1, pid: 42, bounds: screen, isOwn: false)
        let settings = WindowStamp(id: 2, pid: getpid(), bounds: CGRect(x: 492, y: 87, width: 520, height: 588), isOwn: true)
        let capsule = WindowStamp(id: 3, pid: getpid(), bounds: CGRect(x: 562, y: 38, width: 380, height: 120), isOwn: true, layer: 25)
        let ghost = WindowStamp(id: 4, pid: getpid(), bounds: screen, isOwn: true, layer: 25)
        let alert = WindowStamp(id: 5, pid: 90, bounds: CGRect(x: 600, y: 450, width: 300, height: 200), isOwn: false, layer: 8)
        let tooltip = WindowStamp(id: 6, pid: 90, bounds: CGRect(x: 690, y: 90, width: 50, height: 20), isOwn: false, layer: 30)
        desktop.displayRect = screen
        let image = LiveFrame(id: 1, jpeg: Data(), geometry: LiveGeometry(display: screen, pixels: screen.size), capturedAt: 1)
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: FakeFrames(image))
        func click(_ x: Int, _ y: Int, seen: [WindowStamp], now: [WindowStamp]) async throws -> Rejection? {
            desktop.windowList = WindowList.clickable(now, clickThrough: [ghost.id])
            let context = StepContext(run: gate.ticket, turn: 1, frame: image, windows: WindowList.clickable(seen, clickThrough: [ghost.id]))
            let outcome = await executor.perform(try Step(line: "click \(x) \(y)"), context)
            if case .refused(_, _, let reason, _) = outcome { return reason }
            return nil
        }
        let behind = [ghost, capsule, browser, settings], inFront = [ghost, capsule, settings, browser]
        let covered = try await click(710, 529, seen: behind, now: behind)
        XCTAssertNil(covered, "the settings window is behind the browser")
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 710, y: 529), count: 1)])
        let front = try await click(710, 529, seen: inFront, now: inFront)
        XCTAssertEqual(front, .ownWindow)
        let raised = try await click(710, 529, seen: behind, now: inFront)
        XCTAssertEqual(raised, .ownWindow, "it came to the front after the model looked")
        let floating = try await click(700, 100, seen: behind, now: behind)
        XCTAssertEqual(floating, .ownWindow)
        let overlaid = try await click(700, 100, seen: behind, now: [tooltip] + behind)
        XCTAssertEqual(overlaid, .ownWindow, "also below something else")
        let popup = try await click(710, 529, seen: behind, now: [alert] + behind)
        XCTAssertEqual(popup, .windowChanged)
        desktop.targets = [known("", pid: getpid())]
        let accessibility = try await click(710, 529, seen: behind, now: behind)
        XCTAssertEqual(accessibility, .ownWindow, "Accessibility still has a say")
        XCTAssertEqual(sink.actions.count, 1)
    }

    /// The picture never shows the capsule, so the model may well aim at what a tall one covered.
    func testWhatTheCapsuleCoveredCanBeClickedOnceItHasShrunk() async throws {
        let app = desktop.windowList, capsule = popup(layer: 25, pid: getpid())
        let clicked = try await perform("click 100 60", windows: [capsule] + app)
        XCTAssertNil(clicked)
        desktop.windowList = [popup(layer: 8)] + app
        let opened = try await perform("click 100 60", windows: [capsule] + app)
        XCTAssertEqual(opened, .windowChanged, "another app's window was not there")
        desktop.windowList = [capsule] + app
        let covered = try await perform("click 100 60", windows: [capsule] + app)
        XCTAssertEqual(covered, .ownWindow)
        XCTAssertEqual(sink.actions.count, 1)
    }

    func testKnownFloatingPanelThatMovesOrClosesIsAChange() async throws {
        let normal = desktop.windowList, panel = popup(layer: 8)
        let moved = WindowStamp(id: panel.id, pid: panel.pid, bounds: panel.bounds.offsetBy(dx: 10, dy: 0), isOwn: false, layer: 8)
        let away = WindowStamp(id: panel.id, pid: panel.pid, bounds: CGRect(x: 0, y: 0, width: 20, height: 20), isOwn: false, layer: 8)
        for (seen, now) in [([away] + normal, [panel] + normal), ([panel] + normal, normal), ([panel] + normal, [moved] + normal)] {
            desktop.windowList = now
            let refused = try await perform("click 100 60", windows: seen)
            XCTAssertEqual(refused, .windowChanged)
        }
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testOverlayDoesNotHideAWindowSwapBelowIt() async throws {
        let overlay = popup(layer: 8)
        let seen = [overlay] + desktop.windowList
        desktop.windowList = [overlay, WindowStamp(id: 9, pid: 43, bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: false)]
        let refused = try await perform("click 100 60", windows: seen)
        XCTAssertEqual(refused, .windowChanged)
    }

    // MARK: Opening apps

    func testOpenAppNeedsACurrentTicketAndALiveMonitor() async throws {
        desktop.beforeOpening = { [unowned self] in self.gate.advance(stop: true) }
        let stopped = try await perform("open_app Notes")
        XCTAssertEqual(stopped, .superseded)
        desktop.beforeOpening = nil

        let monitored = MonitoredSink()
        executor = Executor(sink: monitored, gate: gate, desktop: desktop, frames: FakeFrames(makeFrame(id: 1)))
        monitored.listening = false
        let lost = try await perform("open_app Notes")
        XCTAssertEqual(lost, .listeningLost)
        XCTAssertTrue(desktop.opened.isEmpty)
        monitored.listening = true
        let opened = try await perform("open_app Notes")
        XCTAssertNil(opened)
        XCTAssertEqual(desktop.opened, ["Notes"])
    }

    private static let calm = [UInt8](repeating: 100, count: 2560), another = [UInt8](repeating: 220, count: 2560)

    /// Runs `lines` as one reply to a picture of the editor. Notes opens with its own window over the whole screen.
    private func opening(_ lines: [String], before: @escaping (Int, FakeFrames) -> Void = { _, _ in }) async throws -> [Rejection?] {
        let seen = makeFrame(id: 1, signature: Self.calm), frames = FakeFrames(seen)
        desktop = FakeDesktop()
        use(RecordingSink())
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        let context = StepContext(run: gate.ticket, turn: 1, frame: seen, windows: desktop.windowList, front: 42,
                                  focus: desktop.focused.element)
        desktop.beforeOpening = { [unowned self] in
            self.desktop.front = (43, "com.example.notes")
            self.desktop.focused = known("", role: "AXTextArea", pid: 43)
            self.desktop.windowList.insert(WindowStamp(id: 9, pid: 43, bounds: self.desktop.displayRect, isOwn: false), at: 0)
            frames.latest = makeFrame(id: 2, fill: 220, signature: Self.another)
        }
        var refusals: [Rejection?] = []
        for (index, line) in lines.enumerated() {
            before(index, frames)
            if case .refused(_, _, let reason, _) = await executor.perform(try Step(line: line), context) { refusals.append(reason) } else {
                refusals.append(nil)
            }
        }
        return refusals
    }

    func testKeysForAnAppTheReplyOpenedAreSent() async throws {
        let sent = try await opening(["open_app Notes", "key cmd+l", "type hello"])
        XCTAssertEqual(sent, [nil, nil, nil])
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+l")!), .text("hello")])
    }

    func testKeysAfterOpeningAnAppStillAnswerToTheOtherChecks() async throws {
        let other = try await opening(["open_app Notes", "key return"]) { index, _ in
            if index == 1 { (self.desktop.front, self.desktop.focused) = ((42, "com.example.editor"), known("", role: "AXTextField")) }
        }
        XCTAssertEqual(other, [nil, .focusChanged], "only the app that was opened may take it")
        let secret = try await opening(["open_app Notes", "type hunter2"]) { index, _ in if index == 1 { self.desktop.secureInput = true } }
        XCTAssertEqual(secret, [nil, .secureField])
        let password = try await opening(["open_app Notes", "type hunter2"]) { index, _ in
            if index == 1 { self.desktop.focused = known("Password", role: "AXTextField", isPassword: true, pid: 43) }
        }
        XCTAssertEqual(password, [nil, .secureField], "Accessibility knows it without secure input")
        XCTAssertTrue(sink.actions.isEmpty)
        // The first key ends the opening. What comes after it is news again.
        let page = try await opening(["open_app Notes", "key cmd+l", "type hello"]) { index, frames in
            if index == 2 { frames.latest = makeFrame(id: 3, signature: Self.calm) }
        }
        XCTAssertEqual(page, [nil, nil, .staleTarget])
        let dialog = try await opening(["open_app Notes", "key cmd+p", "key return"]) { index, _ in
            if index == 2 { self.desktop.windowList.insert(self.popup(layer: 0, pid: 43), at: 0) }
        }
        XCTAssertEqual(dialog, [nil, nil, .windowChanged])
    }

    /// A dialog or another page in the app the model saw is news to it, also when the reply names that app again.
    func testOpeningTheAppAlreadyInFrontExcusesNothing() async throws {
        for dialog in [true, false] {
            let seen = makeFrame(id: 1, signature: Self.calm), frames = FakeFrames(seen)
            desktop = FakeDesktop()
            use(RecordingSink())
            executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
            let context = StepContext(run: gate.ticket, turn: 1, frame: seen, windows: desktop.windowList, front: 42,
                                      focus: desktop.focused.element)
            if dialog { desktop.windowList.insert(popup(layer: 0, pid: 42), at: 0) } else {
                frames.latest = makeFrame(id: 2, signature: Self.another)
            }
            let opened = await executor.perform(try Step(line: "open_app Editor"), context)
            XCTAssertTrue(opened.ran)
            guard case .refused(_, _, let reason, _) = await executor.perform(try Step(line: "key return"), context) else {
                XCTFail("Return went to something the model never saw"); continue
            }
            XCTAssertEqual(reason, dialog ? .windowChanged : .staleTarget)
            XCTAssertTrue(sink.actions.isEmpty)
        }
    }

    func testOnlyOpeningAnAppExcusesAChangeAndOnlyForKeys() async throws {
        let point = try await opening(["open_app Notes", "click 100 60"])
        XCTAssertEqual(point, [nil, .windowChanged], "the point is from the picture before")
        let pixels = try await opening(["open_app Notes", "click 100 60"]) { index, _ in if index == 1 { self.desktop.windowList.removeFirst() } }
        XCTAssertEqual(pixels, [nil, .staleTarget])
        let key = try await opening(["key down", "key cmd+l"]) { index, frames in
            if index == 1 { frames.latest = makeFrame(id: 2, signature: Self.another) }
        }
        XCTAssertEqual(key, [nil, .staleTarget], "nothing was opened")
    }

    // MARK: Keyboard

    func testKeyboardWaitsForSkySteersOwnPanelToGiveItBack() async throws {
        desktop.ownsKeyboard = true
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .ownWindow)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.desktop.ownsKeyboard = false
        }
        let typed = try await perform("type hello")
        XCTAssertNil(typed)
    }

    func testEditingKeysAreProtectedLikeTyping() async throws {
        desktop.focused = LiveTarget()
        for line in ["key delete", "key cmd+v", "key cmd+x", "key space", "key a"] {
            desktop.woken = []
            let sent = try await perform(line)
            XCTAssertNil(sent, line)
            XCTAssertEqual(desktop.woken, [42], "\(line) changes the field, so the app is asked for its tree first")
        }
        desktop.woken = []
        for line in ["key cmd+a", "key down", "key cmd+c"] {
            let harmless = try await perform(line)
            XCTAssertNil(harmless, line)
        }
        XCTAssertEqual(desktop.woken, [], "nothing is edited")
        desktop.focused = field()
        desktop.targets = [field()]
        try await perform("click 100 60")
        for line in ["key cmd+a", "key delete", "key space"] {
            let elsewhere = try await perform(line)
            XCTAssertEqual(elsewhere, .focusChanged, line)
        }
    }

    // MARK: Keys and what the model saw

    /// Several commands of one reply, planned on one picture.
    private func reply(_ lines: [String], frame: LiveFrame = makeFrame(id: 1, signature: [UInt8](repeating: 100, count: 2560)),
                       before: (Int) -> Void = { _ in }) async throws -> [Rejection?] {
        turn += 1
        let windows = desktop.windowList, front = desktop.front?.pid, focus = desktop.focused.element
        var results: [Rejection?] = []
        for (index, line) in lines.enumerated() {
            before(index)
            let context = StepContext(run: gate.ticket, turn: turn, frame: frame, windows: windows, front: front, focus: focus)
            let outcome = await executor.perform(try Step(line: line), context)
            if case .refused(_, _, let reason, _) = outcome { results.append(reason); break }
            results.append(nil)
        }
        return results
    }

    func testAKeyGoesOnlyWhereTheModelSawTheKeyboard() async throws {
        for line in ["key return", "type hello", "key escape", "key cmd+s"] {
            use(RecordingSink())
            desktop.focused = field()
            let moved = try await reply([line]) { _ in self.desktop.focused = self.field() }
            XCTAssertEqual(moved, [.focusChanged], line)
            desktop.front = (77, "com.example.other")
            desktop.focused = known("", role: "AXTextField", pid: 77)
            let same = try await reply([line])
            XCTAssertEqual(same, [nil], line)
            let switched = try await reply([line]) { _ in self.desktop.front = (42, "com.example.editor"); self.desktop.focused = self.field() }
            XCTAssertEqual(switched, [.focusChanged], line)
            XCTAssertEqual(sink.actions.count, 1, line)
        }
    }

    func testADialogBetweenTwoKeysOfAReplyStopsTheSecond() async throws {
        let clicked = field()
        for lines in [["type hello", "key return"], ["click 100 60", "type hello", "key return"], ["key cmd+l", "type hello", "key return"]] {
            for small in [false, true] {
                use(RecordingSink())
                desktop.windowList = [WindowStamp(id: 1, pid: 42, bounds: CGRect(x: 0, y: 0, width: 200, height: 120), isOwn: false)]
                desktop.focused = clicked
                desktop.targets = [clicked]
                let results = try await reply(lines) { index in
                    guard index == lines.count - 1 else { return }
                    // Either it takes the keyboard, or it is a small window and the field is still said to have it.
                    if small { self.desktop.windowList.insert(self.popup(layer: 0, pid: 42), at: 0) } else { self.desktop.focused = known("OK") }
                }
                XCTAssertEqual(results.last, small ? .windowChanged : .focusChanged, "\(lines)")
                XCTAssertFalse(sink.actions.contains(.key(KeyChord("return")!)), "\(lines)")
            }
        }
    }

    func testWindowsThatCannotTakeTheKeyDoNotHoldItBack() async throws {
        let results = try await reply(["type hello", "key return"]) { index in
            if index == 1 { self.desktop.windowList.append(self.popup(layer: 8, pid: 90)); self.desktop.windowList.append(self.popup(layer: 25, pid: getpid())) }
        }
        XCTAssertEqual(results, [nil, nil])
    }

    func testKeysOfAReplyMayMoveTheKeyboardThemselves() async throws {
        let first = field(), second = field()
        desktop.focused = first
        let results = try await reply(["type Ana", "key tab", "type Núñez", "key return"]) { index in if index == 2 { self.desktop.focused = second } }
        XCTAssertEqual(results, [nil, nil, nil, nil])
    }

    func testAnotherScreenHoldsEveryKeyBack() async throws {
        let frames = FakeFrames(makeFrame(id: 2, signature: [UInt8](repeating: 220, count: 700) + [UInt8](repeating: 100, count: 1860)))
        executor = Executor(sink: sink, gate: gate, desktop: desktop, frames: frames)
        for count in 1...3 {
            let results = try await reply(["key return"])
            XCTAssertEqual(results, [.staleTarget])
            XCTAssertEqual(executor.heldBack, count)
        }
        frames.latest = makeFrame(id: 3, signature: [UInt8](repeating: 220, count: 300) + [UInt8](repeating: 100, count: 2260))
        let part = try await reply(["key return"])
        XCTAssertEqual(part, [nil], "a part of the page that moves is no other screen")
        XCTAssertEqual(executor.heldBack, 0)
    }

    // MARK: Holding the button

    func testHoldMoveReleaseAndNothingElseInBetween() async throws {
        for line in ["hold 10 10", "wait 1", "move 100 60"] { let refused = try await perform(line); XCTAssertNil(refused, line) }
        let click = try await perform("click 20 20")
        XCTAssertEqual(click, .invalid)
        let released = try await perform("release 150 90")
        XCTAssertNil(released)
        XCTAssertEqual(sink.actions.first, .dragDown(CGPoint(x: 10, y: 10)))
        XCTAssertEqual(sink.actions.last, .dragUp(CGPoint(x: 150, y: 90)))
        XCTAssertFalse(gate.isHolding)
        let again = try await perform("release 150 90")
        XCTAssertEqual(again, .invalid, "nothing is held")
        let moved = try await perform("move 30 30")
        XCTAssertNil(moved)
        XCTAssertEqual(sink.actions.last, .move(CGPoint(x: 30, y: 30)))
    }

    func testAHeldButtonIsLetGoWhateverInterrupts() async throws {
        for interrupt in [{ $0.advance(stop: true) }, { $0.advance(held: true) }, { $0.replaceSpeech(held: true)! }, { $0.close(); return 0 }, { $0.release(run: $0.ticket); return 0 }]
            as [(LiveGate) -> Int] {
            use(RecordingSink())
            try await perform("hold 10 10")
            XCTAssertTrue(gate.isHolding)
            _ = interrupt(gate)
            XCTAssertEqual(sink.actions.last, .dragUp(CGPoint(x: 10, y: 10)))
            XCTAssertFalse(gate.isHolding)
        }
    }

    // MARK: Typing after a click

    func testDelayedClickFocusStillTargetsTheOriginalField() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        try await perform("click 100 60")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            self.desktop.focused = clicked
        }
        let refused = try await perform("type hello")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.last, .text("hello"))
    }

    func testTransientLaunchPanelMustDisappearBeforeKeyboardInput() async throws {
        let windows = desktop.windowList
        try await perform("open_app Editor")
        desktop.windowList.insert(popup(layer: 0, pid: 42), at: 0)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(self.sink.actions.isEmpty)
            self.desktop.windowList = windows
        }
        let refusal = try await perform("key cmd+l", windows: windows)
        XCTAssertNil(refusal)
        XCTAssertEqual(sink.actions, [.key(try XCTUnwrap(KeyChord("cmd+l")))])
    }

    func testTypingWaitsForTheClickedFieldToTakeFocus() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        try await perform("click 100 60")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.desktop.focused = clicked
        }
        let refused = try await perform("type hello")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.last, .text("hello"))
    }

    func testTypingIsRefusedWhenAnotherFieldKeepsFocus() async throws {
        desktop.targets = [field()]
        try await perform("click 100 60")
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged)
        XCTAssertEqual(sink.actions.count, 1)
        // Another look does not make it the right field; another click does.
        turn = 2
        let second = try await perform("type hello")
        XCTAssertEqual(second, .focusChanged)
        desktop.targets = [desktop.focused]
        try await perform("click 100 60")
        let third = try await perform("type hello")
        XCTAssertNil(third)
    }

    func testTypingIsRefusedWhenAnotherAppHasTheKeyboard() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        desktop.focused = clicked
        try await perform("click 100 60")
        desktop.front = (77, "com.example.other")
        desktop.focused = known("", role: "AXTextField", pid: 77)
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged)
    }

    func testButtonThatOpensAFieldAllowsTypingOnlyWhenFocusMoved() async throws {
        desktop.targets = [known("Search")]
        try await perform("click 100 60")
        let refused = try await perform("type hello")
        XCTAssertEqual(refused, .focusChanged, "the old field still has the keyboard")

        desktop.targets = [known("Search")]
        try await perform("click 100 60")
        desktop.focused = field()
        let moved = try await perform("type hello")
        XCTAssertNil(moved)
    }

    func testSelectAllKeepsTheFieldAndTabLeavesIt() async throws {
        let clicked = field()
        desktop.targets = [clicked]
        desktop.focused = clicked
        try await perform("click 100 60")
        try await perform("key cmd+a")
        try await perform("type one")
        try await perform("key tab")
        desktop.focused = field()
        let refused = try await perform("type two")
        XCTAssertNil(refused)
        XCTAssertEqual(sink.actions.suffix(2), [.key(KeyChord("tab")!), .text("two")])
    }

    func testTypingStopsWhenFocusMovesPartWay() async throws {
        let other = field()
        desktop.onFocus = { [unowned self] in if !self.sink.actions.isEmpty { self.desktop.focused = other } }
        let refused = try await perform("type abcdefghijklmnop")
        XCTAssertEqual(refused, .focusChanged)
        XCTAssertEqual(sink.actions, [.text("abcdefgh")])
    }

    func testInterruptedTypingReportsWhatIsAlreadyInTheField() async throws {
        executor.checkUser = { [unowned self] in
            if self.sink.actions.count == 1 { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        let context = StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1), windows: desktop.windowList, front: desktop.front?.pid, focus: desktop.focused.element)
        let part = await executor.perform(try Step(line: "type abcdefghijkl"), context)
        XCTAssertTrue(part.forModel.contains("first 8 of 12 characters"))

        use(RecordingSink())
        executor.checkUser = { [unowned self] in
            if self.sink.actions.count == 1 { throw Refusal(code: "speaking", message: "the user started speaking", reason: .superseded) }
        }
        let whole = await executor.perform(try Step(line: "type ALPHA-42"), StepContext(run: gate.ticket, turn: 1, frame: makeFrame(id: 1),
                                                                                       windows: desktop.windowList, front: desktop.front?.pid, focus: desktop.focused.element))
        XCTAssertEqual(whole.forModel, "sent")
    }

    func testElementsWithEqualHashesAreStillDifferent() {
        final class SameHash: NSObject {
            override var hash: Int { 7 }
            override func isEqual(_ object: Any?) -> Bool { self === object as AnyObject? }
        }
        let a = ElementRef(pid: 1, role: "AXTextField", object: SameHash()), b = ElementRef(pid: 1, role: "AXTextField", object: SameHash())
        XCTAssertEqual(a.hashValue, b.hashValue)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, a)
    }
}
