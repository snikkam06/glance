import CoreVideo
import SkySteerCore
import XCTest
@testable import LiveBrain

@MainActor final class MenuNavigationTests: XCTestCase {
    private let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), calls = Counter()
    private let calm = [UInt8](repeating: 80, count: Signature.rows * Signature.columns)
    private lazy var frames = FakeFrames(makeFrame(id: 1, signature: calm))

    private func start(_ replies: [[String]], adaptive: Bool = false, align: Bool = false,
                       check: @escaping @Sendable (Int, [String: Any]) -> Void = { _, _ in }) -> LiveBrain {
        var options = LiveOptions()
        options.liveMode = true
        options.alignMenuPointer = align
        options.settle = 10
        options.maxTurns = replies.count + 1
        options.effort = "none"
        options.adaptiveReasoning = adaptive
        let calls = calls
        let brain = LiveBrain(options: options, key: "offline", frames: frames, desktop: desktop, sink: sink,
                              log: nil, onEvent: events.add, reader: { request, _, first, line in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            first()
            if (body["instructions"] as? String)?.hasPrefix("Advise a colleague") == true { line("skip"); return }
            let n = calls.next()
            check(n, body)
            for item in n <= replies.count ? replies[n - 1] : ["done"] { line(item) }
        })
        brain.start()
        brain.submit("Choose the specified item")
        return brain
    }

    private func finish(_ brain: LiveBrain) async {
        let finished = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(finished)
        brain.shutdown()
    }

    func testMenuSyntaxRequiresAnExplicitAction() throws {
        XCTAssertEqual(try Step(line: "menu 20 30 click").command, .click(x: 20, y: 30, .left))
        XCTAssertEqual(try Step(line: "menu 20 30 right").command, .click(x: 20, y: 30, .right))
        XCTAssertEqual(try Step(line: "menu 20 30 hover").command, .move(x: 20, y: 30))
        for line in ["menu 1 2", "menu 1 2 double", "menu nan 2 hover", "menu 1 2 click extra"] {
            XCTAssertThrowsError(try Step(line: line))
        }
        XCTAssertFalse(LiveProfile.localCommands.contains("menu"))
    }

    func testCustomMenuWaitsPastHighlightAndShowsExpandedSubmenuBeforeSelecting() async throws {
        desktop.targets = [LiveTarget(), LiveTarget(), LiveTarget()]
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 400, 240, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let native = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(native, [])
        memset(CVPixelBufferGetBaseAddress(native), 90, CVPixelBufferGetDataSize(native))
        CVPixelBufferUnlockBaseAddress(native, [])
        let brain = start([["menu 40 10 click", "click 150 80"], ["menu 80 50 hover", "key return"],
                           ["click 150 65"], ["done"]]) { n, body in
            if n == 1 {
                XCTAssertTrue((body["instructions"] as? String)?.contains("menu x y hover") == true)
                XCTAssertTrue((body["instructions"] as? String)?.contains("For pointer-only tasks") == true)
            }
            if n == 3 {
                let input = body["input"] as? [[String: Any]]
                let parts = input?.last?["content"] as? [[String: Any]]
                XCTAssertEqual(parts?.filter { $0["type"] as? String == "input_image" }.count, 2)
                XCTAssertTrue((parts?.first?["text"] as? String)?.contains("changed area") == true)
            }
        }
        let hovering = await waitUntil { self.sink.actions.count == 2 }
        XCTAssertTrue(hovering)
        let frame = try XCTUnwrap(frames.latest)
        var signature = calm
        // A prior row loses its highlight while the hovered parent gains one.
        for x in 10...28 {
            signature[6 * Signature.columns + x] = 20
            signature[16 * Signature.columns + x] = 200
        }
        func show(_ id: Int) {
            frames.latest = LiveFrame(id: id, jpeg: frame.jpeg, geometry: frame.geometry, capturedAt: nowMs(),
                                      signature: signature, pixels: frame.pixels, width: frame.width, height: frame.height,
                                      original: OriginalBuffer(native))
        }
        show(2)
        try await Task.sleep(for: .milliseconds(190))
        XCTAssertEqual(calls.count, 2, "A row highlight alone must not end the hover")
        for y in 16...30 {
            for x in 29...59 { signature[y * Signature.columns + x] = 190 }
        }
        show(3)
        await finish(brain)
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 40, y: 10), count: 1), .move(CGPoint(x: 80, y: 50)),
                                      .click(CGPoint(x: 150, y: 65), count: 1)])
        XCTAssertEqual(events.events.filter { $0.kind == .request }.compactMap(\.frameID), [1, 1, 3, 3])
    }

    func testHoverWaitsPastTheGapBetweenSiblingMenus() async throws {
        // Closing the previous submenu changes a large contiguous rectangle
        // and can leave a quiet frame before the next hover timer fires.
        var first = calm, second = calm
        for y in 8..<30 {
            for x in 30..<55 {
                first[y * Signature.columns + x] = 20
                second[y * Signature.columns + x] = 140
            }
        }
        let before = makeFrame(id: 1, signature: first)
        let input = nowMs() - 150
        let gap = LiveFrame(id: 2, jpeg: before.jpeg, geometry: before.geometry, capturedAt: input + 50, signature: calm)
        let transition = try XCTUnwrap(MenuTransition(step: Step(line: "menu 80 45 hover"), native: false,
                                                      live: true, holding: false, before: before, input: input))
        XCTAssertNotNil(transition.expandedRegion(in: gap))
        frames.latest = gap
        let replacement = Task {
            try await Task.sleep(for: .milliseconds(80))
            frames.latest = LiveFrame(id: 3, jpeg: before.jpeg, geometry: before.geometry, capturedAt: nowMs(), signature: second)
        }
        let observed = await transition.observe(frames, valid: { true })
        try await replacement.value
        XCTAssertEqual(observed?.id, 3)
    }

    func testNamedMenuItemUsesForegroundPopupOverAnotherWindow() async {
        let point = CGPoint(x: 80, y: 40)
        let item = known("Open", role: "AXMenuItem")
        desktop.targets = [item, item]
        desktop.matches = [point]
        desktop.windowList = [WindowStamp(id: 12, pid: 42, bounds: desktop.display(), isOwn: false, layer: 101),
                              WindowStamp(id: 20, pid: 71, bounds: desktop.display(), isOwn: false)]
        await finish(start([["click_label Open", "key return"], ["done"]]))
        XCTAssertEqual(sink.actions, [.click(point, count: 1)])
        XCTAssertEqual(calls.count, 2)
    }

    func testForeignOverlayCannotReceiveNamedMenuClicks() async {
        desktop.matches = [CGPoint(x: 80, y: 40)]
        desktop.targets = [known("Open", role: "AXMenuBarItem")]
        desktop.windowList.insert(WindowStamp(id: 12, pid: 71, bounds: desktop.display(), isOwn: false, layer: 101), at: 0)
        await finish(start([["click_label Open", "key return"]]))
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testNamedMenuItemUnderTransparentOverlayRequiresThePopupHit() async {
        let item = known("Open", role: "AXMenuItem")
        desktop.matches = [CGPoint(x: 70, y: 35)]
        desktop.targets = [item, item]
        desktop.windowList = [WindowStamp(id: 11, pid: 81, bounds: desktop.display(), isOwn: false, layer: 100),
                              WindowStamp(id: 12, pid: 42, bounds: desktop.display(), isOwn: false, layer: 8),
                              WindowStamp(id: 13, pid: 71, bounds: desktop.display(), isOwn: false)]
        desktop.pointerWindowID = 12
        await finish(start([["click_label Open", "key return"], ["done"]], align: true))
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 70, y: 35), count: 1)])
    }

    func testPlainClicksCannotBypassARefusedMenuOnTheSameScreen() async {
        desktop.windowList.insert(WindowStamp(id: 11, pid: 81, bounds: desktop.display(), isOwn: false, layer: 8), at: 0)
        desktop.pointerWindowID = 11
        await finish(start([["menu 70 30 click"], ["click 71 31"], ["click 69 30"], ["click 150 50"]], align: true) { n, body in
            guard n == 2 else { return }
            let input = body["input"] as? [[String: Any]]
            XCTAssertTrue(input?.contains { ($0["content"] as? String)?.contains("input restrictions") == true } == true)
        })
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testChangingGestureCannotPressThroughARefusedMenu() async {
        desktop.windowList.insert(WindowStamp(id: 11, pid: 81, bounds: desktop.display(), isOwn: false, layer: 8), at: 0)
        desktop.pointerWindowID = 11
        await finish(start([["menu 70 30 click"], ["hold 71 31", "release 71 31"], ["click 69 30 double"], ["done"]], align: true))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testRetryIsScopedToTheSameSurfaceAndClearedByOtherInput() throws {
        var watch = ProgressWatch()
        func visit(_ line: String, pid: Int32 = 42, window: Int = 1, color: UInt8 = 80) throws -> ProgressWatch.Visit {
            let document = WindowStamp(id: window, pid: pid, bounds: desktop.display(), isOwn: false)
            return try XCTUnwrap(watch.visit(Step(line: line), after: nil, pid: pid, windows: [document],
                                              focus: nil, frame: makeFrame(id: 1, fill: color, signature: calm)))
        }
        let opener = try visit("menu 80 30 click")
        watch.missed(opener)
        XCTAssertTrue(watch.retryingMenu(try visit("click 82 31")))
        XCTAssertTrue(watch.retryingMenu(try visit("drag 80 31 98 52")))
        XCTAssertFalse(watch.retryingMenu(try visit("hold 112 30")))
        XCTAssertFalse(watch.retryingMenu(try visit("click 82 60")))
        XCTAssertFalse(watch.retryingMenu(try visit("click 82 31", window: 2)))
        XCTAssertFalse(watch.retryingMenu(try visit("click 82 31", pid: 81)))
        XCTAssertFalse(watch.retryingMenu(try visit("click 82 31", color: 170)))
        watch.dispatched(.move(x: 4, y: 5), visit: nil, native: false)
        XCTAssertFalse(watch.retryingMenu(opener))
    }

    func testNativePopupIsABoundaryEvenForOrdinaryClicks() async {
        desktop.targets = [known("Options", role: "AXPopUpButton")]
        await finish(start([["click 60 30", "key return", "click 60 55"], ["done"]]))
        XCTAssertEqual(sink.actions, [.click(CGPoint(x: 60, y: 30), count: 1)])
    }

    func testStopDuringHoverDropsDependentInput() async {
        let brain = start([["menu 50 20 hover", "click 100 20"], ["key return"]])
        let sent = await waitUntil { !self.sink.actions.isEmpty }
        XCTAssertTrue(sent)
        brain.stopTask()
        await finish(brain)
        XCTAssertEqual(sink.actions, [.move(CGPoint(x: 50, y: 20))])
        XCTAssertEqual(calls.count, 1)
    }

    func testSearchRequiresAFreshDecisionAndNeverQueuesReturn() async throws {
        let field = try XCTUnwrap(desktop.focused.element)
        desktop.texts[field] = "sample"
        let sink = sink
        await finish(start([["key f6", "type sample", "key return", "key space"], ["key return"], ["done"]]) { n, body in
            guard n == 2 else { return }
            XCTAssertEqual(sink.actions, [.key(KeyChord("f6")!), .text("sample")])
            let input = body["input"] as? [[String: Any]]
            XCTAssertTrue(input?.contains { ($0["content"] as? String)?.contains("Return and later lines did not run") == true } == true)
            let parts = input?.last?["content"] as? [[String: Any]]
            XCTAssertTrue((parts?.first?["text"] as? String)?.contains("highlighted") == true)
            XCTAssertTrue(parts?.contains { ($0["type"] as? String) == "input_image" } == true)
        })
        XCTAssertEqual(sink.actions, [.key(KeyChord("f6")!), .text("sample"), .key(KeyChord("return")!)])
    }

    func testMismatchStillBlocksANewReturnAndDependentActions() async throws {
        let field = try XCTUnwrap(desktop.focused.element)
        desktop.texts[field] = "sa"
        await finish(start([["type sample", "wait 1", "key numpadenter"], ["key return", "key space"], ["done"]]))
        XCTAssertEqual(sink.actions, [.text("sample")])
        XCTAssertTrue(events.events.contains { $0.reason == .staleTarget })
    }

    func testSearchFieldRejectsAQueryAppendedToOldText() async throws {
        desktop.focused = known("", role: "AXSearchField")
        desktop.texts[try XCTUnwrap(desktop.focused.element)] = "old sample"
        await finish(start([["type sample"], ["key return", "key space"], ["done"]]))
        XCTAssertEqual(sink.actions, [.text("sample")])
    }

    func testOpaqueSearchRequiresANewerPictureAndASeparateSelection() async throws {
        desktop.focused = known("", role: "AXGroup")
        let brain = start([["move 60 40", "key f5", "type sample", "key return"], ["key numpadenter"], ["done"]])
        let sent = await waitUntil { self.sink.actions.last == .text("sample") }
        XCTAssertTrue(sent)
        let result = makeFrame(id: 2, mark: CGRect(x: 35, y: 30, width: 80, height: 12), signature: calm)
        frames.latest = LiveFrame(id: 2, jpeg: result.jpeg, geometry: result.geometry, capturedAt: nowMs(),
                                  signature: calm, pixels: result.pixels, width: result.width, height: result.height)
        await finish(brain)
        XCTAssertEqual(sink.actions, [.move(CGPoint(x: 60, y: 40)), .key(KeyChord("f5")!), .text("sample"),
                                      .key(KeyChord("numpadenter")!)])
    }

    func testFrozenOpaqueSearchRefusesReturnAndEventuallyPauses() async {
        desktop.focused = known("", role: "AXGroup")
        await finish(start([["type sample", "key return"], ["key return"], ["key return"], ["key return"], ["key right"]]))
        XCTAssertEqual(sink.actions, [.text("sample")])
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testFrameDuringFocusWaitDoesNotVerifyLaterText() async {
        desktop.focused = known("", role: "AXGroup")
        let frames = frames, sink = sink
        desktop.onFocus = {
            guard frames.latest?.id == 1, sink.actions.last == .key(KeyChord("f5")!) else { return }
            frames.latest = makeFrame(id: 2)
        }
        await finish(start([["key f5", "type sample"], ["key return", "key space"], ["done"]]))
        XCTAssertEqual(frames.latest?.id, 2)
        XCTAssertEqual(sink.actions, [.key(KeyChord("f5")!), .text("sample")])
    }

    func testLineBreakCannotSubmitAnUnseenQuery() async {
        desktop.focused = known("", role: "AXGroup")
        await finish(start([["type sample\\nmore", "key right"], ["done"]]))
        XCTAssertEqual(sink.actions, [.text("sample")])
    }

    func testMultilineTextAreaRetainsLineBreaks() async {
        desktop.focused = known("", role: "AXTextArea")
        await finish(start([["type sample\\nmore"], ["done"]]))
        XCTAssertEqual(sink.actions, [.text("sample"), .key(KeyChord("return")!), .text("more")])
    }

    func testMultilineExceptionDoesNotFollowFocusOutOfTheEditor() async {
        desktop.focused = known("", role: "AXTextArea")
        desktop.onFocus = { [weak desktop, sink] in
            if sink.actions.last == .text("sample") { desktop?.focused = known("", role: "AXTextField") }
        }
        await finish(start([["type sample\\nmore"], ["done"]]))
        XCTAssertEqual(sink.actions, [.text("sample")])
    }

    func testNavigationKeyNeedsAnotherLookBeforeReturn() async {
        await finish(start([["key down", "key return", "key space"], ["done"]]))
        XCTAssertEqual(sink.actions, [.key(KeyChord("down")!)])
    }

    func testNearbyRepeatedMenuAttemptsReplanWithoutSendingAgain() async {
        await finish(start([["menu 80 30 click"], ["menu 82 31 click"], ["menu 79 29 click", "key return"],
                            ["menu 80 31 click", "click 20 20"]]))
        XCTAssertEqual(sink.actions.count, 2)
        XCTAssertEqual(calls.count, 4)
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testInterleavedMenuLoopBlocksLaterLinesAndPausesOnRetry() async {
        await finish(start([["menu 80 30 click"], ["key escape"], ["key escape", "menu 83 32 click"],
                            ["key left", "click 79 29", "key return"], ["key up"],
                            ["key escape", "menu 84 31 click"], ["key return"]]))
        XCTAssertEqual(calls.count, 6)
        XCTAssertEqual(sink.actions.filter { if case .click = $0 { return true }; return false }.count, 2)
        XCTAssertFalse(sink.actions.contains(.key(KeyChord("return")!)))
        XCTAssertTrue(events.events.contains { $0.reason == .stuck })
    }

    func testRepeatedMoveShortcutIsWithheldAfterIgnoredAdvice() async {
        await finish(start([["move 50 60", "key f3"], ["click 40 20"], ["move 52 59", "key f3"],
                            ["click 57 36"], ["move 51 63", "key f3"], ["move 53 60", "key f3", "key return"],
                            ["key down"], ["done"]]))
        XCTAssertEqual(sink.actions.filter { $0 == .key(KeyChord("f3")!) }.count, 3)
        XCTAssertFalse(sink.actions.contains(.key(KeyChord("return")!)))
        XCTAssertTrue(sink.actions.contains(.key(KeyChord("down")!)))
    }

    func testVisitsRespectDifferentRowsDocumentsAndRealProgress() throws {
        var watch = ProgressWatch()
        let frame = makeFrame(id: 1, signature: calm)
        func visit(_ line: String, window: Int = 1, image: LiveFrame? = nil) throws -> ProgressWatch.Visit {
            let windows = [WindowStamp(id: window, pid: 42, bounds: desktop.display(), isOwn: false)]
            return try XCTUnwrap(watch.visit(try Step(line: line), after: nil, pid: 42, windows: windows,
                                             focus: nil, frame: image ?? frame))
        }
        let item = try visit("menu 70 30 hover")
        for _ in 0..<2 { watch.dispatched(.move(x: 70, y: 30), visit: item, native: false) }
        let otherRow = try visit("menu 70 44 hover")
        let otherWindow = try visit("menu 70 30 hover", window: 7)
        let otherScreen = try visit("menu 70 30 hover", image: makeFrame(id: 2, signature: calm.map { $0 + 25 }))
        XCTAssertFalse(watch.blocks(otherRow))
        XCTAssertFalse(watch.blocks(otherWindow))
        XCTAssertFalse(watch.blocks(otherScreen))
        XCTAssertTrue(watch.blocks(item))
        watch.dispatched(.scroll(x: 70, y: 30, .down, amount: 3), visit: nil, native: false)
        XCTAssertFalse(watch.blocks(item))
    }

    func testTypingAloneDoesNotReplenishMenuAttemptsOrClearABlock() throws {
        var watch = ProgressWatch()
        let step = try Step(line: "menu 70 30 click")
        let frame = makeFrame(id: 1, signature: calm)
        func visit(_ frame: LiveFrame) throws -> ProgressWatch.Visit {
            try XCTUnwrap(watch.visit(step, after: nil, pid: 42, windows: desktop.windows(), focus: nil, frame: frame))
        }
        let item = try visit(frame)
        for query in ["one", "two"] {
            XCTAssertFalse(watch.blocks(item))
            watch.dispatched(step.command, visit: item, native: false)
            watch.dispatched(.type(query), visit: nil, native: false)
            watch.dispatched(.key(KeyChord("escape")!), visit: nil, native: false)
        }
        XCTAssertTrue(watch.blocks(item))
        XCTAssertFalse(watch.stalled)
        watch.dispatched(.type("three"), visit: nil, native: false)
        let changed = try visit(makeFrame(id: 2, mark: CGRect(x: 5, y: 5, width: 80, height: 60), signature: calm))
        XCTAssertFalse(watch.blocks(changed))
        XCTAssertTrue(watch.blocks(item))
        XCTAssertTrue(watch.stalled)
    }

    func testShortcutBudgetSurvivesTypedSearchesAndVaryingEscapePrefix() async {
        await finish(start([["move 50 60", "key f7", "type one"], ["key escape"],
                            ["key escape", "move 52 59", "key f7"], ["type two"],
                            ["move 51 63", "key f7", "type three"], ["key escape", "move 53 60", "key f7", "key right"],
                            ["done"]]) { n, body in
            if n == 6 {
                let input = body["input"] as? [[String: Any]]
                XCTAssertTrue(input?.contains { ($0["content"] as? String)?.contains("switch routes") == true } == true)
            }
        })
        XCTAssertEqual(sink.actions.filter { $0 == .key(KeyChord("f7")!) }.count, 3)
        XCTAssertFalse(sink.actions.contains(.key(KeyChord("right")!)))
        XCTAssertTrue(sink.actions.contains(.text("three")))
    }

    func testTypingRetainsARefusedActionOnlyInItsOriginalContext() {
        let frame = makeFrame(id: 1, signature: calm)
        func entry(_ command: LiveCommand, screen: [UInt8]) -> ProgressWatch.Entry {
            .init(action: command, pid: 42, window: 1, focus: nil, image: screen, geometry: frame.geometry)
        }
        var watch = ProgressWatch()
        let item = entry(.click(x: 10, y: 20, .left), screen: calm)
        watch.sent(item)
        watch.sent(item)
        XCTAssertTrue(watch.repeats(item))
        watch.sent(entry(.type("one"), screen: calm))
        XCTAssertTrue(watch.repeats(item))
        XCTAssertTrue(watch.stalled)
        watch.sent(entry(.type("two"), screen: calm.map { $0 + 20 }))
        XCTAssertFalse(watch.repeats(item))
        XCTAssertFalse(watch.stalled)
    }

    func testStandaloneShortcutRequiresTheSameFocusAndExcludesEditingKeys() throws {
        var watch = ProgressWatch()
        let frame = makeFrame(id: 1, signature: calm)
        func visit(_ key: String, focus: ElementRef?) throws -> ProgressWatch.Visit? {
            watch.visit(try Step(line: "key " + key), after: nil, pid: 42, windows: desktop.windows(), focus: focus, frame: frame)
        }
        let field = known("", role: "AXTextField").element
        for key in ["escape", "return", "tab", "down", "delete", "cmd+a", "cmd+v", "cmd+forwarddelete", "shift+b"] {
            XCTAssertNil(try visit(key, focus: field))
        }
        let shortcut = try XCTUnwrap(visit("shift+f9", focus: field))
        for _ in 0..<3 {
            XCTAssertFalse(watch.blocks(shortcut))
            watch.dispatched(.key(KeyChord("shift+f9")!), visit: shortcut, native: false)
            watch.dispatched(.type("value"), visit: nil, native: false)
        }
        let otherField = try XCTUnwrap(visit("shift+f9", focus: known("", role: "AXTextField").element))
        XCTAssertFalse(watch.blocks(otherField))
        XCTAssertTrue(watch.blocks(shortcut))
    }

    func testColorChangeWithoutBrightnessSignalAndPopupAcrossLeftEdge() throws {
        let before = makeFrame(id: 1, signature: calm)
        let transition = try XCTUnwrap(MenuTransition(step: try Step(line: "menu 180 60 hover"), native: false,
            live: true, holding: false, before: before, input: 2, pid: 42, windows: desktop.windows()))
        func changed(_ rows: Range<Int>) -> LiveFrame {
            var pixels = before.pixels
            for y in rows {
                for x in 52..<170 {
                    let i = (y * before.width + x) * 4
                    pixels[i] += 10
                    pixels[i + 2] -= 10
                }
            }
            return LiveFrame(id: 3, jpeg: before.jpeg, geometry: before.geometry, capturedAt: 3, signature: calm,
                             pixels: pixels, width: before.width, height: before.height)
        }
        XCTAssertNil(transition.colorRegion(in: changed(50..<65)))
        let panel = changed(20..<92)
        XCTAssertNil(transition.expandedRegion(in: panel))
        XCTAssertFalse(ProgressWatch.Colors(before).matches(ProgressWatch.Colors(panel)))
        XCTAssertTrue(try XCTUnwrap(transition.colorRegion(in: panel)).contains(CGPoint(x: 72, y: 88)))
        let popup = WindowStamp(id: 17, pid: 42, bounds: CGRect(x: 35, y: 20, width: 120, height: 88), isOwn: false, layer: 101)
        XCTAssertTrue(try XCTUnwrap(transition.popupRegion(in: [popup])).contains(popup.bounds))
        XCTAssertNil(transition.popupRegion(in: [WindowStamp(id: 17, pid: 71, bounds: popup.bounds, isOwn: false, layer: 101)]))
        XCTAssertTrue(transition.contextualRegion.contains(CGPoint(x: 180, y: 60)))
    }

    func testUncertainShortcutIncludesContextCropWithoutClaimingSuccess() async throws {
        let base = try XCTUnwrap(frames.latest)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 400, 240, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let native = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(native, [])
        memset(CVPixelBufferGetBaseAddress(native), 80, CVPixelBufferGetDataSize(native))
        CVPixelBufferUnlockBaseAddress(native, [])
        frames.latest = LiveFrame(id: 1, jpeg: base.jpeg, geometry: base.geometry, capturedAt: nowMs(),
                                  signature: calm, pixels: base.pixels, width: base.width, height: base.height,
                                  original: OriginalBuffer(native))
        await finish(start([["move 90 50", "key f3"], ["done"]]) { n, body in
            guard n == 2 else { return }
            let input = body["input"] as? [[String: Any]]
            let parts = input?.last?["content"] as? [[String: Any]]
            XCTAssertEqual(parts?.filter { $0["type"] as? String == "input_image" }.count, 2)
            XCTAssertTrue((parts?.first?["text"] as? String)?.contains("No clear menu expansion") == true)
        })
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(sink.actions, [.move(CGPoint(x: 90, y: 50)), .key(KeyChord("f3")!)])
    }

    func testChangedScreenAllowsTheSamePointOnTheNextLevel() {
        var watch = ProgressWatch()
        func item(_ y: Double, _ image: [UInt8]) -> ProgressWatch.Entry {
            .init(action: .move(x: 60, y: y), pid: 42, window: 1, focus: nil,
                  image: image, geometry: makeFrame(id: 1).geometry, menu: true)
        }
        watch.sent(item(40, calm))
        watch.sent(item(41, calm))
        XCTAssertFalse(watch.repeats(item(40, calm.map { $0 + 50 })))
        XCTAssertFalse(watch.repeats(item(54, calm)))
        XCTAssertTrue(watch.repeats(item(39, calm)))
    }

    func testCorrectionDuringHoverDiscardsMenuObservation() async {
        let brain = start([["menu 50 20 hover", "click 100 20"], ["done"]]) { n, body in
            if n == 2 {
                let input = body["input"] as? [[String: Any]]
                let parts = input?.last?["content"] as? [[String: Any]]
                XCTAssertFalse((parts?.first?["text"] as? String)?.contains("menu expansion") == true)
            }
        }
        let sent = await waitUntil { !self.sink.actions.isEmpty }
        XCTAssertTrue(sent)
        brain.submit("Leave it open")
        await finish(brain)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(sink.actions, [.move(CGPoint(x: 50, y: 20))])
    }

    func testInterleavedMoveAndKeyRecoveryIsAdvisoryAndBoostsOneDecision() async {
        await finish(start([["move 50 60", "key f3"], ["click 42 40"], ["move 52 59", "key f3"],
                            ["click 57 36"], ["move 51 63", "key f3"], ["key down"], ["done"]], adaptive: true) { n, body in
            if n == 6 {
                let input = body["input"] as? [[String: Any]]
                XCTAssertTrue(input?.contains { ($0["content"] as? String)?.contains("switch routes") == true } == true)
            }
            XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], n == 6 ? "medium" : "none")
        })
        XCTAssertEqual(calls.count, 7)
        XCTAssertEqual(sink.actions.count, 9)
    }

    func testDifferentAppsScreensAndShortcutsDoNotCountAsTheSameRoute() {
        var watch = ProgressWatch()
        let screen = makeFrame(id: 1, signature: calm)
        let other = makeFrame(id: 2, signature: calm.map { $0 + 40 })
        let batch: [LiveCommand] = [.move(x: 45, y: 55), .key(KeyChord("f3")!)]
        XCTAssertFalse(watch.recurringRoute(batch, pid: 42, frame: screen))
        XCTAssertFalse(watch.recurringRoute(batch, pid: 99, frame: screen))
        XCTAssertFalse(watch.recurringRoute(batch, pid: 42, frame: other))
        XCTAssertFalse(watch.recurringRoute([batch[0], .key(KeyChord("f4")!)], pid: 42, frame: screen))
        XCTAssertFalse(watch.recurringRoute(batch, pid: 42, frame: screen))
    }
}
