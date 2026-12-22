import XCTest
import SkySteerCore
import Providers
@testable import LiveBrain

@MainActor final class VoiceNavigationTests: XCTestCase {
    private let desktop = FakeDesktop(), sink = RecordingSink(), events = Collector()
    private let frames = FakeFrames(makeFrame(id: 10)), server = FakeServer()
    private var brain: LiveBrain!
    private var ticket = 0

    override func setUp() async throws {
        let server = server, events = events
        server.reply = { request, _ in request.answer(["done"]) }
        brain = LiveBrain(options: LiveOptions(), key: "offline", frames: frames, desktop: desktop, sink: sink,
                          log: nil, onEvent: events.add, connect: { try server.connect() })
        brain.start()
        ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
    }

    override func tearDown() async throws { brain.shutdown() }

    private func say(_ words: String) throws {
        let revision = try XCTUnwrap(brain.gate.reviseSpeech(ticket))
        brain.previewSpeech(words, ticket: ticket, revision: revision)
    }

    private func finish(_ text: String) async throws {
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice(text, ticket: next, original: ticket, enabled: true)
        let finished = await waitUntil { !self.brain.isTaskOpen }
        XCTAssertTrue(finished)
    }

    func testGrowingRouteKeepsOnlyTheSharedPrefixStable() {
        var timing = VoiceNavigation.Stability()
        func update(_ words: String, _ time: Double) -> [Double] {
            timing.update(VoiceNavigation.parse(words), at: time, live: true)
        }
        XCTAssertEqual(update("Open Safari", 0), [180])
        XCTAssertEqual(update("Open Safari and go to YouTube", 75), [42, 255])
        XCTAssertEqual(update("Open Safari and go to Google", 90), [42, 270])
        XCTAssertEqual(update("Open Chrome and go to Google", 100), [142, 280])
        XCTAssertEqual(update("Open Chrome and go to Google and", 150), [142, 142])
        XCTAssertEqual(update("Other words", 160), [])
        XCTAssertEqual(update("Open Chrome", 165), [345])
        var standard = VoiceNavigation.Stability()
        let route = VoiceNavigation.parse("Open Safari and go to YouTube")
        XCTAssertEqual(standard.update(route, at: 0, live: false), [180, 180])
    }

    func testRevisingTheSecondClauseDoesNotLaunchTwiceOrSendTheOldSite() async throws {
        desktop.front = (42, "com.apple.Safari")
        let flight = VoiceFlight(ticket: ticket, gate: brain.gate, frames: frames, desktop: desktop, sink: sink)
        func partial(_ words: String) throws {
            let revision = try XCTUnwrap(brain.gate.reviseSpeech(ticket))
            flight.update(words, revision: revision, live: true, socket: nil) { _, _, _ in nil }
        }
        try partial("Open Safari and go to YouTube")
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        XCTAssertTrue(desktop.sites.isEmpty)
        try partial("Open Safari and go to Google")
        let visited = await waitUntil { !self.desktop.sites.isEmpty }
        XCTAssertTrue(visited)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(desktop.sites.map { $0.0.host }, ["www.google.com"])
        flight.cancel()
    }

    func testOpenThenSiteBeforeFinalExactlyOnce() async throws {
        desktop.front = (42, "com.apple.Safari")
        let began = nowMs()
        try say("Open Safari")
        let early = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(early)
        print("Synthetic partial to app dispatch (ms)", Int(nowMs() - began))
        XCTAssertTrue(brain.isAwaitingSpeech)
        try say("Open Safari and go to YouTube")
        let site = await waitUntil { !self.desktop.sites.isEmpty }
        XCTAssertTrue(site)
        XCTAssertEqual(desktop.sites.first?.1, "com.apple.Safari")
        XCTAssertEqual(desktop.sites.first?.0.absoluteString, "https://www.youtube.com/")
        try await finish("Open Safari and go to YouTube.")
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(desktop.sites.count, 1)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertTrue(events.kinds().contains(.finished))
    }

    func testDirectBrowserRouteOpensCanvaOnceWithoutModelRequests() async throws {
        desktop.front = (42, "com.apple.Safari")
        let text = "Open up Safari and go to Canva"
        try say(text)
        _ = await waitUntil { !self.desktop.sites.isEmpty }
        try await finish(text)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(desktop.sites.map { $0.0.absoluteString }, ["https://www.canva.com/"])
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(VoiceNavigation.parse("Open up Canva").actions, [.site("https://www.canva.com/")])
    }

    func testAStalledCaptureDuringBrowserActivationBlocksTheSite() async throws {
        let flight = VoiceFlight(ticket: ticket, gate: brain.gate, frames: frames, desktop: desktop, sink: sink)
        let revision = try XCTUnwrap(brain.gate.reviseSpeech(ticket))
        let route = VoiceNavigation.parse("Open Safari and visit Google")
        let launch = Task { await flight.navigate(route, run: ticket, version: revision, readyAt: [0, 0]) }
        let opened = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(opened)
        frames.checkedAt = nowMs() - 700
        desktop.front = (42, "com.apple.Safari")
        await launch.value
        XCTAssertEqual(flight.sent, [.app("Safari")])
        XCTAssertTrue(desktop.sites.isEmpty)
    }

    func testCorrectionBeforeAndAfterDispatch() async throws {
        try say("Open Notes")
        try say("Open Safari")
        let ran = await waitUntil { self.desktop.opened == ["Safari"] }
        XCTAssertTrue(ran)
        try say("Open Safari, actually Chrome")
        let changed = await waitUntil { self.desktop.opened.count == 2 }
        XCTAssertTrue(changed)
        try await finish("Open Safari, actually Chrome.")
        XCTAssertEqual(desktop.opened, ["Safari", "Google Chrome"])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testFinalOutrunsDebounce() async throws {
        try say("Open Safari")
        try await finish("Open Chrome")
        XCTAssertEqual(desktop.opened, ["Google Chrome"])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testRelativeCommandsOnceEvenWithRepeatedSnapshots() async throws {
        desktop.front = (42, "com.apple.Safari")
        let words = "New tab and go back and go forward and scroll down"
        try say(words)
        let ran = await waitUntil { self.sink.actions.count == 4 }
        XCTAssertTrue(ran)
        try say(words)
        try await finish(words)
        XCTAssertEqual(sink.actions, [.key(KeyChord("cmd+t")!), .key(KeyChord("cmd+[")!), .key(KeyChord("cmd+]")!),
                                      .scroll(CGPoint(x: 100, y: 60), lines: 6)])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testEscapeAndLateCallbacks() async throws {
        try say("Open Safari and go to YouTube")
        _ = try XCTUnwrap(brain.gate.takeOver(escape: true))
        try await Task.sleep(for: .milliseconds(280))
        XCTAssertNil(brain.gate.reviseSpeech(ticket))
        XCTAssertTrue(desktop.opened.isEmpty && desktop.sites.isEmpty && server.requests.isEmpty)
    }

    func testRevisionAtLastMomentAndNonNavigationInputAreBlocked() async throws {
        let gate = brain.gate
        let revision = try XCTUnwrap(gate.reviseSpeech(ticket))
        XCTAssertThrowsError(try gate.post(.text("test"), run: ticket, sink: sink, revision: revision))
        XCTAssertThrowsError(try gate.post(.key(KeyChord("return")!), run: ticket, sink: sink, revision: revision))
        XCTAssertThrowsError(try gate.post(.key(KeyChord("cmd+t")!), run: ticket, sink: sink))
        let current = ticket
        desktop.beforeOpening = { _ = gate.reviseSpeech(current) }
        try say("Open Safari")
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(desktop.opened.isEmpty && sink.actions.isEmpty)
    }

    func testPasswordAndSecureInputBlockEarlyProcessing() async throws {
        desktop.secureInput = true
        try say("Open Safari and find the picture of my dog")
        try await Task.sleep(for: .milliseconds(360))
        desktop.secureInput = false
        desktop.focused = known("Secret", isPassword: true)
        try say("Open Notes")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(desktop.opened.isEmpty && server.requests.isEmpty)
    }

    func testGrammarRejectsUnsafeOrAmbiguousInput() {
        for text in ["Open Terminal", "Open Safari settings", "Don't open Safari", "Visit file:///tmp/x",
                     "Open https://example.org/logout", "Buy now", "Say open Safari", "Type go back", "Send it"] {
            XCTAssertTrue(VoiceNavigation.parse(text).actions.isEmpty, text)
        }
        let route = VoiceNavigation.parse("Open Safari and go to YouTube and play my latest playlist")
        XCTAssertEqual(route.actions, [.app("Safari"), .site("https://www.youtube.com/")])
        XCTAssertFalse(route.complete)
    }

    func testPlanningIsReadOnlyAndFinalKnowsWhatWasSent() async throws {
        server.reply = { request, _ in request.answer(request.number == 1 ? ["key return", "type BAD"] : ["done"]) }
        try say("Open Safari and find the current playlist")
        let asked = await waitUntil { self.server.requests.count == 1 }
        XCTAssertTrue(asked)
        let first = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(first.pictures, 1)
        XCTAssertNil(first.body["max_output_tokens"])
        XCTAssertTrue((first.body["instructions"] as? String)?.contains("still speaking") == true)
        XCTAssertTrue(first.text.contains("open Safari"))
        XCTAssertTrue(sink.actions.isEmpty)
        frames.latest = makeFrame(id: 11)
        try await finish("Open Safari and find the current playlist for me")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertTrue(server.requests.last?.text.contains("Already dispatched locally") == true)
        XCTAssertFalse(server.requests.last?.text.contains("key return") == true)
        XCTAssertEqual(events.events.first(where: { $0.kind == .request })?.frameID, 11)
    }

    func testLateFinalPreservesLocalLaunchReceiptForTheCorrection() async throws {
        try say("Open Safari")
        let early = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(early)
        let original = ticket
        let accepted = try XCTUnwrap(brain.gate.advance(from: original, accept: true))
        ticket = brain.gate.advance(held: true)
        brain.hearVoice("Open Safari and edit the poster", ticket: accepted, original: original, enabled: true)
        brain.holdForSpeech(ticket: ticket)
        try await finish("Actually change the heading instead")
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(request.text.contains("Open Safari and edit the poster"))
        XCTAssertTrue(request.text.contains("Actually change the heading instead"))
        XCTAssertTrue(request.text.contains("Already dispatched locally in this utterance: open Safari"))
    }

    func testPlanningIsBoundedAndDiscardedOnCorrection() async throws {
        server.reply = { request, _ in request.answer(["The playlist is on the left."]) }
        try say("Find the playlist on the screen")
        let initial = await waitUntil { self.server.requests.count == 1 }
        XCTAssertTrue(initial)
        try say("Find the playlist on the screen and show the most recent song")
        let second = await waitUntil { self.server.requests.count == 2 }
        XCTAssertTrue(second)
        try say("Find the album instead and display only its cover")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(server.requests.count, 2)
        try say("Open Safari")
        try await finish("Open Safari")
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(desktop.opened, ["Safari"])
    }
}

@MainActor final class DirectLaunchTests: XCTestCase {
    private let desktop = FakeDesktop(), events = Collector(), server = FakeServer(), metrics = LivePerformance()

    private func start(live: Bool = true, key: String = PlanAccess.reference,
                       frames: FakeFrames = FakeFrames(makeFrame(id: 1)),
                       sink: any InputSink = RecordingSink(), log: LiveRunLog? = nil) -> LiveBrain {
        let server = server
        server.reply = { request, _ in request.answer(["done"]) }
        var options = LiveOptions()
        options.liveMode = live
        let brain = LiveBrain(options: options, key: key, frames: frames, desktop: desktop,
                              sink: sink, log: log, onEvent: events.add, reader: { _, _, _, _ in throw Rejection.invalid },
                              connect: { try server.connect() }, performance: metrics)
        brain.start()
        return brain
    }

    private func finish(_ brain: LiveBrain, line: UInt = #line) async {
        let ended = await waitUntil { !brain.isTaskOpen }
        XCTAssertTrue(ended, line: line)
    }

    func testOnlyCompleteNamedLaunchesQualify() {
        XCTAssertEqual(VoiceNavigation.directLaunch("Please open Notes.")?.actions, [.app("Notes")])
        XCTAssertEqual(VoiceNavigation.directLaunch("Open Safari and visit Google")?.actions,
                       [.app("Safari"), .site("https://www.google.com/")])
        for words in ["Open Notes and edit this", "Open Notes and", "Open Notes and visit Google",
                      "Open Safari, actually Chrome", "Open Safari\nand go back", "Go back", "New tab",
                      "Open https://example.org", "Open Terminal", "Open Safari and go to Google then click"] {
            XCTAssertNil(VoiceNavigation.directLaunch(words), words)
        }
    }

    func testTypedLaunchAvoidsRequestAndRetainsContext() async throws {
        let brain = start()
        defer { brain.shutdown() }
        desktop.front = (42, "com.apple.Safari")
        brain.hear(text: "Open Safari and visit Google", sent: Sent(at: nowMs(), waitMs: 40, focusReady: true))
        await finish(brain)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertEqual(desktop.sites.map { $0.0.host }, ["www.google.com"])
        XCTAssertEqual(desktop.sites.first?.1, "com.apple.Safari")
        XCTAssertEqual(metrics.localActions, 2)
        XCTAssertEqual(metrics.estimatedSavings, 1)
        XCTAssertNotNil(metrics.firstAction)
        XCTAssertNil(metrics.firstOutput)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(events.kinds().last, .finished)
        brain.submit("Find the search field there")
        await finish(brain)
        let next = try XCTUnwrap(server.requests.first)
        XCTAssertNil(metrics.firstAction)
        XCTAssertNotNil(metrics.firstOutput)
        XCTAssertTrue(next.text.contains("Already dispatched locally"))
        XCTAssertTrue(next.text.contains("Open Safari and visit Google"))
        XCTAssertEqual(desktop.opened, ["Safari"])
    }

    func testEarlyActionsAreTimedFromTheFinalWithoutLoggingDestinations() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try LiveRunLog(folder: folder.path)
        let brain = start(log: log)
        defer { brain.shutdown() }
        desktop.front = (42, "com.apple.Safari")
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        let words = "Open Safari and go to YouTube"
        let revision = try XCTUnwrap(brain.gate.reviseSpeech(ticket))
        brain.previewSpeech(words, ticket: ticket, revision: revision)
        let visited = await waitUntil { !self.desktop.sites.isEmpty }
        XCTAssertTrue(visited)
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice(words, ticket: next, original: ticket, enabled: true)
        await finish(brain)
        XCTAssertTrue(server.requests.isEmpty)
        let task = try XCTUnwrap(TraceHistory.load(folder: folder.path).first)
        XCTAssertEqual(task.actionMs.count, 2)
        let first = try XCTUnwrap(task.firstActionMs)
        XCTAssertLessThan(first, 0)
        XCTAssertEqual(first, Double(try XCTUnwrap(metrics.firstAction)), accuracy: 1)
        XCTAssertEqual(metrics.estimatedSavings, 1)
        let raw = try String(contentsOfFile: log.path, encoding: .utf8)
        for text in [raw, String(decoding: TraceHistory.export(task), as: UTF8.self)] {
            XCTAssertTrue(text.contains("open_app") && text.contains("open_site"))
            XCTAssertFalse(text.lowercased().contains("youtube") || text.lowercased().contains("safari"))
        }
    }

    func testFinalOnlyLaunchWaitsForFinalAndSkipsModel() async throws {
        let brain = start()
        defer { brain.shutdown() }
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        XCTAssertTrue(desktop.opened.isEmpty && server.requests.isEmpty)
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice("Open Notes", ticket: next, original: ticket, enabled: false)
        await finish(brain)
        XCTAssertEqual(desktop.opened, ["Notes"])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testUnconfirmedFocusNonLiveAndNonPlanRequestsKeepModelPath() async {
        for (live, key, ready) in [(true, PlanAccess.reference, false), (false, PlanAccess.reference, true),
                                   (true, "offline", true)] {
            let brain = start(live: live, key: key)
            brain.hear(text: "Open Notes", sent: Sent(at: nowMs(), waitMs: 40, focusReady: ready))
            await finish(brain)
            brain.shutdown()
        }
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func testNoLaunchFromAnUnsafeSurfaceOrWithoutMonitoring() async {
        let brain = start()
        defer { brain.shutdown() }
        desktop.focused = known("Secret", isPassword: true)
        brain.submit("Open Notes")
        await finish(brain)
        desktop.focused = known("Field")
        desktop.secureInput = true
        brain.submit("Visit Google")
        await finish(brain)
        desktop.secureInput = false
        desktop.front = (42, "com.apple.keychainaccess")
        brain.submit("Open Notes")
        await finish(brain)
        desktop.front = (42, "com.example.editor")
        let sink = MonitoredSink()
        sink.listening = false
        let unmonitored = start(sink: sink)
        defer { unmonitored.shutdown() }
        unmonitored.submit("Open Notes")
        await finish(unmonitored)
        XCTAssertTrue(desktop.opened.isEmpty && desktop.sites.isEmpty)
        XCTAssertEqual(events.events.last?.reason, .listeningLost)
    }

    func testCorrectionInterruptsLaunchWaitAndRetainsTheReceipt() async throws {
        let brain = start()
        defer { brain.shutdown() }
        desktop.afterOpening = { try await Task.sleep(for: .seconds(10)) }
        brain.submit("Open Safari and visit Google")
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        brain.submit("Open Notes")
        await finish(brain)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertTrue(desktop.sites.isEmpty)
        XCTAssertEqual(server.requests.count, 1)
        let next = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(next.text.contains("New words from the user: Open Notes"))
        XCTAssertTrue(next.text.contains("Already dispatched locally in this utterance: open Safari"))
    }

    func testSiteLaunchRechecksProtectionAtCommit() async {
        let brain = start()
        defer { brain.shutdown() }
        desktop.beforeVisiting = { [weak desktop] in desktop?.secureInput = true }
        brain.submit("Visit Google")
        await finish(brain)
        XCTAssertTrue(desktop.sites.isEmpty)
        XCTAssertNil(metrics.firstAction)
    }

    func testTakeoverBeforeCommitAndContinueNeverExecuteTheOldLaunch() async throws {
        let brain = start()
        defer { brain.shutdown() }
        desktop.beforeOpening = { [weak brain] in brain?.stopTask(.takeoverEscape) }
        brain.submit("Open Safari and visit Google")
        await finish(brain)
        XCTAssertTrue(brain.canContinue)
        XCTAssertNil(metrics.firstAction)
        brain.continueTask()
        await finish(brain)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertTrue(desktop.opened.isEmpty && desktop.sites.isEmpty)
    }

    func testEscapeDoesNotWaitForAStalledPostLaunchCapture() async throws {
        let frames = FakeFrames(makeFrame(id: 1))
        let brain = start(frames: frames)
        defer { brain.shutdown() }
        desktop.afterOpening = { frames.checkedAt = nowMs() }
        let ticket = brain.gate.advance(held: true)
        brain.holdForSpeech(ticket: ticket)
        let next = try XCTUnwrap(brain.gate.advance(from: ticket, accept: true))
        brain.hearVoice("Open Notes and compare the documents", ticket: next, original: ticket, enabled: true)
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(brain.isTaskOpen)
        let escape = nowMs()
        brain.stopTask(.takeoverEscape)
        await finish(brain)
        let elapsed = nowMs() - escape
        print("Synthetic Esc during a stalled capture to task release (ms)", Int(elapsed))
        XCTAssertLessThan(elapsed, 250, "Esc should release the task without waiting for the capture timeout")
        XCTAssertTrue(brain.canContinue)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(desktop.opened, ["Notes"])
    }

    func testPauseDuringActivationAlreadyKnowsAboutTheLaunch() async throws {
        let brain = start()
        defer { brain.shutdown() }
        desktop.afterOpening = { try await Task.sleep(for: .seconds(10)) }
        brain.submit("Open Safari and visit Google")
        let launched = await waitUntil { !self.desktop.opened.isEmpty }
        XCTAssertTrue(launched)
        XCTAssertNotNil(metrics.firstAction)
        XCTAssertNil(metrics.duration)
        brain.stopTask(.takeoverEscape)
        await finish(brain)
        XCTAssertTrue(brain.canContinue)
        brain.continueTask()
        await finish(brain)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(request.text.contains("Sent to the Mac: #1 open_app"))
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertTrue(desktop.sites.isEmpty)
    }
}
