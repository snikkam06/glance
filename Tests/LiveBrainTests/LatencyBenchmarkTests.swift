import Providers
import SkySteerCore
import XCTest
@testable import LiveBrain

/// Both revisions run the same picture-driven script. No live provider, desktop, or cost
/// assigned to a cache hit. Upload counts expose reuse independently of simulated latency.
@MainActor final class LatencyBenchmarkTests: XCTestCase {
    private let rounds = min(20, max(1, Int(ProcessInfo.processInfo.environment["OVC_BENCH_ROUNDS"] ?? "") ?? 1))

    func testLoadingAndBatchedClicks() async {
        for ticks in [0, 2, 10, 24] {
            for _ in 0..<rounds { await measure(loadingTicks: ticks) }
        }
    }

    private enum Navigation: CaseIterable { case typed, final, growing }

    func testNavigation() async throws {
        for mode in Navigation.allCases {
            for _ in 0..<rounds { try await navigate(mode) }
        }
    }

    /// Include keyboard handoff for Send. Speech starts at the first usable partial
    /// (or at the final when early action is disabled), with no microphone or speech engine.
    private func navigate(_ mode: Navigation) async throws {
        let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector(), server = FakeServer()
        desktop.beforeOpening = { [weak desktop] in desktop?.front = (42, "com.apple.Safari") }
        server.reply = { request, _ in
            request.begin()
            Task {
                try? await Task.sleep(for: .milliseconds(180))
                request.say(request.number == 1 ? "open_app Safari\ndone" : "done")
                request.endText()
                request.end()
            }
        }
        var options = LiveOptions()
        options.liveMode = true
        options.effort = "none"
        options.tier = "priority"
        let brain = LiveBrain(options: options, key: PlanAccess.reference, frames: FakeFrames(makeFrame(id: 1)),
                              desktop: desktop, sink: sink, log: nil, onEvent: events.add,
                              reader: { _, _, _, _ in throw Rejection.invalid }, connect: { try server.connect() })
        brain.start()
        defer { brain.shutdown() }
        let start = nowMs()
        var words = "Open Safari"
        switch mode {
        case .typed:
            let held = brain.holdForTyping()
            let ready = await brain.waitForFocus(sentAt: start, ticket: held)
            XCTAssertTrue(ready)
            let ticket = try XCTUnwrap(brain.gate.advance(from: held, accept: true))
            brain.hear(text: words, ticket: ticket, sent: Sent(at: start, waitMs: nowMs() - start, focusReady: ready))
        case .final, .growing:
            let held = brain.gate.advance(held: true)
            brain.holdForSpeech(ticket: held)
            if mode == .growing {
                brain.previewSpeech(words, ticket: held, revision: try XCTUnwrap(brain.gate.reviseSpeech(held)))
                try await Task.sleep(for: .milliseconds(75))
                words += " and go to YouTube"
                brain.previewSpeech(words, ticket: held, revision: try XCTUnwrap(brain.gate.reviseSpeech(held)))
                try await Task.sleep(for: .milliseconds(275))
            }
            let ticket = try XCTUnwrap(brain.gate.advance(from: held, accept: true))
            brain.hearVoice(words, ticket: ticket, original: held, enabled: mode == .growing)
        }
        let ended = await waitUntil { !brain.isTaskOpen }
        let total = Int(nowMs() - start)
        XCTAssertTrue(ended && events.kinds().contains(.finished))
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(desktop.sites.map { $0.0.host }, mode == .growing ? ["www.youtube.com"] : [])
        XCTAssertTrue(sink.actions.isEmpty)
        let elapsed = Int(try XCTUnwrap(desktop.firstLaunch) - start)
        print("NAVIGATION mode=\(mode) first=\(elapsed) total=\(total) requests=\(server.requests.count)")
    }

    /// Both scripts are valid on this build. This isolates the cost of the
    /// extra model turn without predicting which reply a real model will pick.
    func testPlanningOrder() async throws {
        for round in 0..<rounds {
            for early in [round.isMultiple(of: 2), !round.isMultiple(of: 2)] {
                let plan = "task_brief Compare totals", open = "open_app Notes"
                let script = (early ? [open + "\nplan_task", plan] : ["plan_task", plan, open])
                    + ["click 100 60\nreview_task", "done"]
                let desktop = FakeDesktop(), sink = RecordingSink(), server = FakeServer(), events = Collector()
                let frames = FakeFrames(makeFrame(id: 1))
                desktop.front = (41, "com.example.editor")
                desktop.beforeOpening = { [weak desktop] in
                    desktop?.front = (42, "com.apple.Notes")
                    frames.latest = makeFrame(id: 2)
                }
                server.reply = { request, _ in
                    request.begin()
                    Task {
                        try? await Task.sleep(for: .milliseconds(180))
                        request.say(request.number <= script.count ? script[request.number - 1] : "finish unverified")
                        request.endText()
                        request.end()
                    }
                }
                var options = LiveOptions(config: ProviderConfig(model: OpenAIModel.terra.id, apiKey: PlanAccess.reference,
                                                                 effort: .noReasoning))
                options.liveMode = true
                options.adaptiveReasoning = true
                let brain = LiveBrain(options: options, key: PlanAccess.reference, frames: frames, desktop: desktop,
                                      sink: sink, log: nil, onEvent: events.add,
                                      reader: { _, _, _, _ in throw Rejection.invalid }, connect: { try server.connect() })
                brain.start()
                defer { brain.shutdown() }
                let start = nowMs()
                brain.submit("Open Notes and compare totals in the two documents")
                let ended = await waitUntil(5) { !brain.isTaskOpen }
                let total = Int(nowMs() - start)
                XCTAssertTrue(ended && events.kinds().contains(.finished))
                XCTAssertEqual(desktop.opened, ["Notes"])
                XCTAssertEqual(sink.actions, [.click(CGPoint(x: 100, y: 60), count: 1)])
                XCTAssertEqual(server.requests.count, script.count)
                let first = Int(try XCTUnwrap(desktop.firstLaunch) - start)
                print("PLANNING launch=\(early ? "before" : "after") first=\(first) total=\(total) requests=\(server.requests.count)")
            }
        }
    }

    private func measure(loadingTicks: Int) async {
        let screen = LoadingScreen(loadingTicks), desktop = FakeDesktop(), events = Collector()
        desktop.matches = [CGPoint(x: 140, y: 60)]
        let server = FakeServer()
        server.reply = { request, _ in
            // Decide from the uploaded image, never from the screen at response time.
            let input = request.body["input"] as? [[String: Any]]
            let parts = input?.last?["content"] as? [[String: Any]]
            let url = parts?.last?["image_url"] as? String
            let picture = url?.split(separator: ",").last.flatMap { Data(base64Encoded: String($0))?.first }
            request.begin()
            Task {
                try? await Task.sleep(for: .milliseconds(180))
                switch picture {
                case 0: request.say("wait 900")
                case 1:
                    request.say("visi curious tilt\nclick 60 60\n")
                    try? await Task.sleep(for: .milliseconds(100))
                    request.say("click_label Open\ndone")
                case 3: request.say("done")
                default: request.say("finish unverified Missing result")
                }
                request.endText()
                request.end()
            }
        }
        var options = LiveOptions()
        options.liveMode = true
        options.effort = "none"
        options.tier = "priority"
        options.maxTurns = 8
        let brain = LiveBrain(options: options, key: PlanAccess.reference, frames: screen, desktop: desktop, sink: screen,
                              log: nil, onEvent: events.add, reader: { _, _, _, _ in throw Rejection.invalid },
                              connect: { try server.connect() })
        brain.start()
        defer { brain.shutdown() }
        let start = nowMs()
        screen.begin(start)
        brain.submit("Select the control when ready, then click Open.")
        let ended = await waitUntil(5) { !brain.isTaskOpen }
        let elapsed = Int(nowMs() - start)
        let requests = server.requests
        let linked = requests.filter { $0.body["previous_response_id"] != nil }.count
        let pictures = requests.reduce(0) { $0 + $1.pictures }
        let result = screen.result
        XCTAssertTrue(ended && events.kinds().contains(.finished))
        XCTAssertEqual(result.posted, 2)
        XCTAssertEqual(result.wrong, 0)
        XCTAssertGreaterThanOrEqual(requests.last?.pictures ?? 0, 1, "Verify with the new screen")
        print("LATENCY ticks=\(loadingTicks) first=\(Int(result.first - start)) total=\(elapsed) requests=\(requests.count) linked=\(linked) pictures=\(pictures) wrong=\(result.wrong)")
    }
}

/// A 30 Hz loading animation, two successive buttons, then a result. A posted click
/// becomes visible on the next tick. The synthetic image byte identifies the visible step.
private final class LoadingScreen: LiveFrameSource, InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private let loadingTicks: Int
    private var start = nowMs(), posts: [Double] = [], wrong = 0
    private static let interval = 1000.0 / 30
    private let frame = makeFrame(id: 0)

    init(_ ticks: Int) { loadingTicks = ticks }
    func begin(_ time: Double) { lock.withLock { start = time } }
    var result: (first: Double, posted: Int, wrong: Int) { lock.withLock { (posts.first ?? start, posts.count, wrong) } }
    private func tick(_ time: Double) -> Int { Int((time - start) / Self.interval) }
    private func visible(_ n: Int) -> Int {
        n < loadingTicks ? 0 : 1 + posts.filter { tick($0) < n }.count
    }
    var checkedAt: Double { lock.withLock { start + Double(tick(nowMs())) * Self.interval } }
    var latest: LiveFrame? {
        lock.withLock {
            let n = tick(nowMs()), state = visible(n)
            let drawn = state <= 1 ? min(loadingTicks, n) : tick(posts[state - 2]) + 1
            var signature = [UInt8](repeating: 100, count: Signature.columns * Signature.rows)
            for i in 0..<(state == 3 ? 400 : 40) {
                signature[i] = state == 0 ? (n.isMultiple(of: 2) ? 10 : 60) : UInt8(100 + state * 40)
            }
            return LiveFrame(id: drawn, jpeg: Data([UInt8(state)]), geometry: frame.geometry,
                             capturedAt: start + Double(drawn) * Self.interval, signature: signature,
                             pixels: frame.pixels, width: frame.width, height: frame.height)
        }
    }
    func perform(_ action: InputAction) throws {
        try lock.withLock {
            let time = nowMs()
            guard posts.count < 2, visible(tick(time)) == posts.count + 1,
                  action == .click(CGPoint(x: posts.isEmpty ? 60 : 140, y: 60), count: 1) else {
                wrong += 1
                throw Rejection.invalid
            }
            posts.append(time)
        }
    }
}
