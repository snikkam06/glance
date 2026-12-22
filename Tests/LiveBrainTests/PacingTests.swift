import CoreGraphics
import XCTest
import SkySteerCore
@testable import LiveBrain

/// How long the brain waits for a new look after a turn: long enough to see what its input did, never twice.
@MainActor final class PacingTests: XCTestCase {
    private var options = LiveOptions()
    private var interval: Double { 1000 / options.fps }

    func testInputGetsItsSettleTimeAndAWaitAddsNone() {
        func look(_ input: Double?, _ wait: Double?) -> Double? { Pacing(input: input, wait: wait).lookAt(settle: 120, interval: 100) }
        XCTAssertNil(look(nil, nil))
        XCTAssertEqual(look(1000, nil), 1120)
        XCTAssertEqual(look(nil, 1000), 900, "the wait itself watched the screen")
        XCTAssertEqual(look(1000, 1030), 1120, "a short wait does not cut the settle time of the click before it")
        XCTAssertEqual(look(1000, 1500), 1400, "a long wait already covered it")
        XCTAssertEqual(look(1500, 1000), 1620)
    }

    // MARK: Through the brain

    /// A screen that is checked every 100 ms, like the real capture, unless the test stalls it.
    private final class Screen: LiveFrameSource, @unchecked Sendable {
        private let lock = NSLock(), start = nowMs()
        private var frame = makeFrame(id: 1, signature: Screen.calm), stalled: Double?
        static let calm = [UInt8](repeating: 100, count: 2560)
        static let changed = [UInt8](repeating: 200, count: 40) + calm.dropFirst(40)
        var latest: LiveFrame? { lock.withLock { frame } }
        var checkedAt: Double { lock.withLock { stalled ?? tick } }
        private var tick: Double { start + ((nowMs() - start) / 100).rounded(.down) * 100 }
        func show(_ id: Int, changed: Bool = true) {
            lock.withLock { (frame, stalled) = (makeFrame(id: id, signature: changed ? Self.changed : Self.calm), nil) }
        }
        func stall() { lock.withLock { stalled = tick } }
    }

    private struct Request { let at: Double, frame: Int, checked: Double }

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Request] = []
        func add(_ request: Request) -> Int { lock.withLock { list.append(request); return list.count } }
        var all: [Request] { lock.withLock { list } }
    }

    private final class Times: InputSink, @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Double] = []
        var all: [Double] { lock.withLock { list } }
        func perform(_ action: InputAction) throws { lock.withLock { list.append(nowMs()) } }
    }

    private let screen = Screen(), requests = Requests(), sink = Times(), events = Collector()

    private func start(_ replies: [[String]]) -> LiveBrain {
        let (screen, requests, events) = (screen, requests, events)
        let brain = LiveBrain(options: options, key: "k", frames: screen, desktop: FakeDesktop(), sink: sink, log: nil,
                              onEvent: { events.add($0) }, reader: { _, _, first, line in
            let call = requests.add(Request(at: nowMs(), frame: screen.latest!.id, checked: screen.checkedAt))
            first()
            for text in call <= replies.count ? replies[call - 1] : ["done"] { line(text) }
        })
        brain.start()
        brain.submit("Close the warning")
        return brain
    }

    private func finish(_ brain: LiveBrain, line: UInt = #line) async {
        let ok = await waitUntil { self.events.saidDone() && !brain.isTaskOpen }
        XCTAssertTrue(ok, line: line)
    }

    func testAWaitThatRanOutAsksAtOnce() async {
        await finish(start([["wait 300"], ["done"]]))
        let gap = requests.all[1].at - requests.all[0].at
        XCTAssertGreaterThanOrEqual(gap, 300)
        // Settling again from the end of the wait took 420 ms at the very least.
        XCTAssertLessThan(gap, 400)
    }

    func testAWaitEndedByAChangeAsksAtOnceWithTheChangedScreen() async {
        let brain = start([["wait 5000", "click 100 60"], ["done"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let changed = nowMs()
        screen.show(2)
        await finish(brain)
        XCTAssertEqual(requests.all[1].frame, 2)
        XCTAssertLessThan(requests.all[1].at - changed, 100)
        XCTAssertTrue(sink.all.isEmpty, "the click planned before the change is dropped")
    }

    func testAShortWaitAfterAClickNeverShowsTheScreenFromBeforeIt() async {
        await finish(start([["click 100 60", "wait 10"], ["done"]]))
        XCTAssertGreaterThanOrEqual(requests.all[1].checked, sink.all[0] + options.settle)
    }

    func testAClickAloneStillGetsItsSettleTime() async {
        await finish(start([["click 100 60"], ["done"]]))
        XCTAssertGreaterThanOrEqual(requests.all[1].checked, sink.all[0] + options.settle)
    }

    func testAnOutdatedScreenAfterAWaitIsNotUsed() async {
        let brain = start([["wait 300"], ["done"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        screen.stall()
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(requests.all.count, 1, "nothing has confirmed the old picture since the wait")
        screen.show(2, changed: false)
        await finish(brain)
        XCTAssertEqual(requests.all[1].frame, 2)
    }

    func testTakeoverDuringAWaitAsksNothingMore() async {
        let brain = start([["wait 300", "click 100 60"], ["click 100 60"]])
        _ = await waitUntil { self.events.kinds().contains(.command) }
        brain.stopTask(.takeoverClick)
        try? await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(requests.all.count, 1)
        XCTAssertTrue(sink.all.isEmpty)
        XCTAssertEqual(events.events.last?.reason, .takeoverClick)
    }

    func testStopReleasesAStalledPostClickWait() async throws {
        try await stopDuringCapture(after: 20)
    }

    func testStopReleasesTheLiveFallbackAfterTheMotionDeadline() async throws {
        options.liveMode = true
        try await stopDuringCapture(after: 310)
    }

    private func stopDuringCapture(after delay: Int) async throws {
        screen.stall()
        let brain = start([["click 100 60"], ["click 100 60"]])
        defer { brain.shutdown() }
        let clicked = await waitUntil { !self.sink.all.isEmpty }
        XCTAssertTrue(clicked)
        try await Task.sleep(for: .milliseconds(delay))
        XCTAssertTrue(brain.isTaskOpen)
        brain.stopTask()
        let ended = await waitUntil(0.25) { !brain.isTaskOpen }
        XCTAssertTrue(ended)
        XCTAssertEqual(requests.all.count, 1)
        XCTAssertEqual(sink.all.count, 1)
    }

    // MARK: A click whose result is already there

    private nonisolated static let calm = [UInt8](repeating: 100, count: 2560), far = [UInt8](repeating: 200, count: 40) + calm.dropFirst(40)
    private nonisolated static let near = calm.indices.map { abs($0 % 64 - 32) <= 3 && abs($0 / 64 - 20) <= 1 ? UInt8(200) : 100 }
    private nonisolated static let spot = CGRect(x: 80, y: 45, width: 40, height: 30)

    private nonisolated static func picture(_ id: Int, at: Double, spot changed: Bool, _ signature: [UInt8]) -> LiveFrame {
        let frame = makeFrame(id: id, mark: changed ? spot : nil, signature: signature)
        return LiveFrame(id: id, jpeg: frame.jpeg, geometry: frame.geometry, capturedAt: at, signature: signature, pixels: frame.pixels,
                         width: frame.width, height: frame.height)
    }

    func testOnlyANewPictureWithTheSpotAndSomethingElseChangedIsAResult() {
        let click = ClickResult(before: Self.picture(1, at: 90, spot: false, Self.calm), pixel: CGPoint(x: 100, y: 60), at: 100)
        func shows(_ id: Int, _ at: Double, _ spot: Bool, _ signature: [UInt8]) -> Bool { click.shows(in: Self.picture(id, at: at, spot: spot, signature)) }
        XCTAssertTrue(shows(2, 110, true, Self.far))
        XCTAssertFalse(shows(2, 100, true, Self.far), "from before the click")
        XCTAssertFalse(shows(1, 110, true, Self.far), "the same picture")
        XCTAssertFalse(shows(2, 110, true, Self.near), "a button that looks pressed")
        XCTAssertFalse(shows(2, 110, false, Self.far), "something else moved")
        XCTAssertFalse(shows(2, 110, false, Self.calm))
    }

    /// The capture as the brain sees it: what a click does is drawn 20 ms later, then every check says nothing moved.
    private final class Reacting: LiveFrameSource, InputSink, @unchecked Sendable {
        let changes: Bool
        private let lock = NSLock()
        private var clicked: [Double] = []
        init(changes: Bool) { self.changes = changes }
        var clicks: [Double] { lock.withLock { clicked } }
        func perform(_ action: InputAction) throws { if case .click = action { lock.withLock { clicked.append(nowMs()) } } }
        var checkedAt: Double { nowMs() }
        var latest: LiveFrame? {
            let drawn = clicks.first.map { $0 + 20 } ?? .infinity
            return changes && nowMs() >= drawn ? PacingTests.picture(2, at: drawn, spot: true, PacingTests.far)
                : PacingTests.picture(1, at: 1, spot: false, PacingTests.calm)
        }
    }

    private func gap(changes: Bool, _ lines: [String]) async -> Double {
        let screen = Reacting(changes: changes), requests = Requests(), events = Collector()
        let brain = LiveBrain(options: options, key: "k", frames: screen, desktop: FakeDesktop(), sink: screen, log: nil,
                              onEvent: { events.add($0) }, reader: { _, _, first, line in
            let call = requests.add(Request(at: nowMs(), frame: screen.latest!.id, checked: 0))
            first()
            for text in call == 1 ? lines : ["done"] { line(text) }
        })
        brain.start()
        brain.submit("Open it")
        _ = await waitUntil { events.saidDone() }
        XCTAssertEqual(requests.all.count, 2)
        XCTAssertEqual(screen.clicks.count, lines.filter { $0.hasPrefix("click") }.count, "no click is repeated")
        return requests.all[1].at - screen.clicks.last!
    }

    func testAVisibleResultIsUsedAtOnceAndAnUnchangedScreenKeepsItsFullTime() async {
        let early = await gap(changes: true, ["click 100 60"])
        XCTAssertGreaterThanOrEqual(early, 20)
        XCTAssertLessThan(early, options.settle)
        // Every check here says the screen is current, which alone is no result.
        let unchanged = await gap(changes: false, ["click 100 60"])
        XCTAssertGreaterThanOrEqual(unchanged, options.settle)
        let waited = await gap(changes: true, ["click 100 60", "wait 10"])
        XCTAssertGreaterThanOrEqual(waited, options.settle - 1)
        let several = await gap(changes: false, ["key tab", "click 100 60"])
        XCTAssertGreaterThanOrEqual(several, options.settle)
    }
}

/// After a switch to another app the next picture waits for its window to stop moving.
final class StillScreenTests: XCTestCase {
    func testAStillScreenIsTakenAfterAShortQuietTime() async {
        let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 50, count: 2560)))
        let start = nowMs()
        let frame = await frames.still(for: 120, timeout: 800)
        XCTAssertEqual(frame?.id, 1)
        XCTAssertGreaterThanOrEqual(nowMs() - start, 115)
        XCTAssertLessThan(nowMs() - start, 400)
    }

    func testAMovingWindowIsWaitedForButNeverLongerThanTheLimit() async {
        let frames = FakeFrames(makeFrame(id: 1, signature: [UInt8](repeating: 50, count: 2560)))
        let mover = Task.detached {
            for id in 2...40 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                frames.latest = makeFrame(id: id, signature: [UInt8](repeating: UInt8(50 + id * 4), count: 2560))
            }
        }
        let start = nowMs()
        let frame = await frames.still(for: 120, timeout: 500)
        mover.cancel()
        XCTAssertGreaterThanOrEqual(nowMs() - start, 480, "it kept moving, so it waited to the limit")
        XCTAssertLessThan(nowMs() - start, 700)
        XCTAssertNotEqual(frame?.id, 1)
    }
}
