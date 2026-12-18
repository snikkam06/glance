import Foundation
import XCTest
@testable import Providers
import SkySteerCore

final class VoiceInputTests: XCTestCase {
    private var socket: FakeSocket!
    private var audio: FakeAudio!
    private var target: RecordingTarget!
    private var clock: ManualClock!
    private var statuses: Recorder<VoiceStatus>!
    private var events: Recorder<VoiceEvent>!
    private var levels: Recorder<Double>!

    override func setUp() { resetFakes() }

    private func resetFakes() {
        socket = FakeSocket()
        audio = FakeAudio()
        target = RecordingTarget()
        clock = ManualClock()
        statuses = Recorder()
        events = Recorder()
        levels = Recorder()
    }

    /// Ticks are driven by hand so every test is deterministic.
    private func makeVoice(_ configure: (inout VoiceOptions) -> Void = { _ in }) -> VoiceInput {
        var options = VoiceOptions()
        options.tick = 3600
        options.readyTimeout = 3600
        configure(&options)
        let (socket, clock, statuses, events, levels) = (self.socket!, self.clock!, self.statuses!, self.events!, self.levels!)
        return VoiceInput(target: target, options: options, audio: audio, connect: { socket },
                          clock: { clock.now }, onStatus: { statuses.add($0) }, onEvent: { events.add($0) },
                          onLevel: { levels.add($0) })
    }

    private func tick(_ voice: VoiceInput) async { await voice.currentEngine?.tick() }

    private func speak(_ seconds: Double = 0.3) { audio.feed(loud: true, seconds: seconds) }

    private var submits: [RecordingTarget.Call] { target.calls.filter { if case .submit = $0 { return true } else { return false } } }



    private func transcription(_ raw: String) throws -> [String: Any] {
        let update = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let input = ((update?["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any]
        return try XCTUnwrap(input?["transcription"] as? [String: Any])
    }









    // MARK: Push to talk

    private func count(_ type: String) -> Int { socket.sentTypes.filter { $0 == type }.count }
    private let append = "input_audio_buffer.append", commit = "input_audio_buffer.commit", clear = "input_audio_buffer.clear"

    /// Holds the key for `seconds`, and sees every piece of sound uploaded.
    private func hold(_ voice: VoiceInput, _ seconds: Double = 0.4) async throws {
        let before = count(append)
        try await voice.start(continuous: false)
        clock.advance(seconds)
        speak(seconds)
        await waitUntil { self.count(self.append) == before + Int((seconds / 0.05).rounded()) }
    }

    /// Lets go. The pieces of sound that come in right after that still count.
    private func letGo(_ voice: VoiceInput) async {
        let commits = count(commit), before = count(append)
        await voice.finishSpeaking()
        speak(0.1)
        await waitUntil { self.count(self.append) == before + 2 }
        await tick(voice)
        XCTAssertEqual(count(commit), commits, "however much sound was waiting")
        clock.advance(0.16)
        await tick(voice)
        await waitUntil { self.count(self.commit) == commits + 1 }
    }

    func testOnDeviceSnapshotsReplaceAndNeverSubmit() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        func snapshot(_ text: String) {
            socket.push(#"{"type":"conversation.item.input_audio_transcription.snapshot","item_id":"p1","transcript":"\#(text)"}"#)
        }
        snapshot("Open safari")
        snapshot("Open Chrome")
        await waitUntil { self.target.snapshots.all.count == 2 }
        XCTAssertEqual(target.snapshots.all, ["Open safari", "Open Chrome"])
        XCTAssertTrue(submits.isEmpty)
        await letGo(voice)
        snapshot("Old callback")
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Chrome"))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(target.snapshots.all.count, 2)
        XCTAssertEqual(submits, [.submit("Open Chrome", stillSpeaking: false, ticket: 2)])
        await voice.abort()
    }

    func testPushToTalkKeepsItsConnectionButNotItsMicrophone() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: false)
        XCTAssertEqual(target.calls, [.hold], "held before any network round trip")
        clock.advance(0.4)
        speak(0.4)
        socket.push(Server.updated)
        await waitUntil { self.count(self.append) == 8 }
        await letGo(voice)
        XCTAssertEqual(count(append), 10, "the end of the last word")
        XCTAssertEqual(audio.stops, 1)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Export the report."))
        await waitUntil { self.statuses.all.last == .listening }
        XCTAssertFalse(socket.closed)

        try await hold(voice)
        await letGo(voice)
        socket.push(Server.committed("p2"))
        socket.push(Server.completed("p2", "As a PDF."))
        await waitUntil { self.submits.count == 2 }
        XCTAssertEqual(target.calls, [.hold, .submit("Export the report.", stillSpeaking: false, ticket: 2),
                                      .hold, .submit("As a PDF.", stillSpeaking: false, ticket: 3)])
        XCTAssertEqual(count("session.update"), 1)
        XCTAssertEqual(audio.stops, 2)
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .listening, .speaking, .transcribing, .listening])
        await voice.abort()
    }

    func testAReleaseDoesNotWaitLongForTheLastSound() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await voice.finishSpeaking()
        await tick(voice)
        XCTAssertEqual(count(commit), 0)
        clock.advance(0.16)
        await tick(voice)
        await waitUntil { self.count(self.commit) == 1 }
        await voice.abort()
    }

    func testTheCommitDoesNotWaitForTheMicrophoneToClose() async throws {
        let voice = makeVoice(), socket = self.socket!, seen = Recorder<Bool>()
        socket.push(Server.updated)
        try await hold(voice)
        audio.onStop = {
            // As slow as it takes, the commit has to get out meanwhile.
            let limit = Date().addingTimeInterval(2)
            while !socket.sentTypes.contains("input_audio_buffer.commit"), Date() < limit { usleep(2000) }
            seen.add(socket.sentTypes.contains("input_audio_buffer.commit"))
        }
        await voice.finishSpeaking()
        clock.advance(0.16)
        await tick(voice)
        XCTAssertEqual(seen.all, [true])
        audio.onStop = nil
        await voice.abort()
    }

    func testATapUploadsNothingAndReleasesTheHold() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await voice.start(continuous: false)
        speak(0.1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        await voice.cancelSpeaking()
        speak()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        XCTAssertEqual(statuses.all, [.listening], "never shown as listening to speech, nor as unheard")
        XCTAssertEqual(audio.stops, 1)
        await voice.abort()
    }

    /// A shortcut is often held longer than a tap. Its sound never becomes part of the next sentence.
    func testACancelledHoldIsClearedAndItsLateFragmentsNameNothing() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await voice.cancelSpeaking()
        await waitUntil { self.socket.sentTypes.last == self.clear }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        try await hold(voice)
        socket.push(Server.delta("dropped", "Copy"))
        await waitUntil { self.events.all.contains(.partial("Copy")) }
        await letGo(voice)
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 4)])
        XCTAssertEqual(count(commit), 1)
        await voice.abort()
    }

    /// The tap takes the hold over from the sentence before, so it must not end it before that sentence is delivered.
    func testATapWhileTheLastSentenceIsTranscribedWaitsForIt() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        try await voice.start(continuous: false)
        await voice.cancelSpeaking()
        XCTAssertEqual(target.calls, [.hold, .hold])
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.target.calls.count == 4 }
        XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2), .nothing(ticket: 3)])
        await voice.abort()
    }

    func testAHoldWithoutWordsSaysSoAndReleases() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.completed("p1", ""))
        await waitUntil { self.statuses.all.last == .listening }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .unheard, .listening])
        await voice.abort()
    }

    func testAMicrophoneThatStopsOnItsOwnDuringAHoldStopsWhatWasHeld() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        audio.end()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertTrue(events.all.contains(.failed(.invalidConfig("The microphone stopped."))))
        XCTAssertEqual(levels.all.last, 0)
    }

    func testAMicrophoneTheEngineClosedReportsNothing() async throws {
        let endings: [(String, (VoiceInput) async -> Void)] = [
            ("release", { await self.letGo($0) }),
            ("cancel", { await $0.cancelSpeaking() }),
            ("retire", { await $0.retire() }),
            ("abort", { await $0.abort() }),
        ]
        for (name, end) in endings {
            resetFakes()
            let voice = makeVoice()
            socket.push(Server.updated)
            try await hold(voice)
            await end(voice)
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertFalse(statuses.all.contains(.failed), name)
            XCTAssertFalse(events.all.contains(.failed(.invalidConfig("The microphone stopped."))), name)
            await voice.abort()
        }
    }

    func testAConnectionLostBetweenPressesIsReplacedWithoutAWord() async throws {
        for idle in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>()
            var options = VoiceOptions()
            options.tick = 3600
            let (clock, statuses) = (self.clock!, self.statuses!)
            let voice = VoiceInput(target: target, options: options, audio: audio,
                                   connect: { opened.add(1); return sockets[opened.all.count - 1] },
                                   clock: { clock.now }, onStatus: { statuses.add($0) })
            try await voice.start(continuous: false)
            await voice.cancelSpeaking()
            if idle { clock.advance(21) } else {
                sockets[0].drop()
                await waitUntil { statuses.all.last == .off }
            }
            try await voice.start(continuous: false)
            XCTAssertTrue(sockets[0].closed)
            XCTAssertEqual(opened.all.count, 2)
            XCTAssertFalse(statuses.all.contains(.failed))
            XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2), .hold])
            clock.advance(0.2)
            await tick(voice)
            sockets[1].drop()
            await waitUntil { statuses.all.last == .failed }
            XCTAssertEqual(target.calls.last, .stop, "while the key is down words may be lost")
            await voice.abort()
        }
    }

    // MARK: A connection kept ready

    private var connections: Connections!
    private var slept: ManualClock!

    /// A lost connection is replaced at once unless a test says otherwise. Ticks stand for the timer.
    private func makeKeptVoice(fails: Error? = nil, _ configure: (inout VoiceOptions) -> Void = { _ in }) async -> VoiceInput {
        let connections = Connections(), slept = ManualClock(), (clock, statuses) = (self.clock!, self.statuses!)
        (self.connections, self.slept, connections.error) = (connections, slept, fails)
        var options = VoiceOptions()
        (options.tick, options.reconnectAfter) = (3600, 0)
        configure(&options)
        let voice = VoiceInput(target: target, options: options, audio: audio, connect: { try connections.open() },
                               clock: { clock.now }, asleep: { slept.now }, onStatus: { statuses.add($0) })
        await voice.keepReady(if: { true })
        socket = connections.all.last
        return voice
    }

    private func makeReady(_ voice: VoiceInput) async {
        socket = connections.all.last
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
    }

    /// Long enough for a connection that should not be opened to be seen.
    private func settle(_ seconds: Double = 0.05) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func deliver(_ id: String, _ text: String, _ voice: VoiceInput) async {
        let before = submits.count
        await letGo(voice)
        socket.push(Server.committed(id))
        socket.push(Server.completed(id, text))
        await waitUntil { self.submits.count == before + 1 }
    }

    func testAKeptConnectionIsOpenBeforeTheFirstPressWithoutAMicrophone() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        await tick(voice)
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        XCTAssertEqual(audio.starts, 0)
        XCTAssertTrue(target.calls.isEmpty && statuses.all.isEmpty, "nobody asked for it yet")

        try await hold(voice)
        await deliver("p1", "Open Notes.", voice)
        XCTAssertEqual(connections.all.count, 1)
        XCTAssertEqual(statuses.all, [.speaking, .transcribing, .listening])
        await voice.abort()
        XCTAssertTrue(socket.closed)
        await settle()
        XCTAssertEqual(connections.all.count, 1, "nothing is opened after the end")
    }

    func testNothingIsOpenedAheadWithoutPermission() async throws {
        let voice = makeVoice()
        await voice.keepReady(if: { false })
        let none = await voice.currentEngine
        XCTAssertNil(none)
        try await voice.start(continuous: false)
        await waitUntil { self.socket.sentTypes == ["session.update"] }
        await voice.abort()
    }

    /// It had nearly used up the time to connect when the key went down.
    func testAPressWhileTheKeptConnectionOpensKeepsItsSoundAndItsTime() async throws {
        let voice = await makeKeptVoice { ($0.languages, $0.keywords) = (["en"], { ["Notes"] }) }
        clock.advance(4.9)
        try await voice.start(continuous: false)
        clock.advance(0.4)
        speak(0.4)
        await waitUntil { self.statuses.all == [.speaking] }
        await tick(voice)
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        XCTAssertEqual(try transcription(socket.sent[0]).keys.sorted(), ["delay", "model"])
        await makeReady(voice)
        await waitUntil { self.count(self.append) == 8 }
        XCTAssertEqual(socket.sentTypes.prefix(3), ["session.update", "session.update", append], "hints, then sound")
        XCTAssertEqual(try transcription(socket.sent[1])["keywords"] as? [String], ["Notes"])
        XCTAssertEqual(connections.all.count, 1)
        clock.advance(5)
        await tick(voice)
        XCTAssertFalse(statuses.all.contains(.failed))
        await voice.abort()
    }

    func testTheTimeForATranscriptBeginsOnceTheServiceHasTheSentence() async throws {
        let voice = await makeKeptVoice()
        try await voice.start(continuous: false)
        clock.advance(0.4)
        speak(0.4)
        await waitUntil { self.statuses.all == [.speaking] }
        await voice.finishSpeaking()
        clock.advance(0.16)
        await tick(voice)
        clock.advance(4)
        await makeReady(voice)
        await waitUntil { self.count(self.commit) == 1 }
        clock.advance(4)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold], "eight seconds after the release, four after the commit")
        clock.advance(1.1)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .stop])
        await voice.abort()
    }

    func testALostKeptConnectionIsReplacedWithoutAWord() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        let old = socket!
        old.drop()
        await waitUntil { self.connections.all.count == 2 }
        XCTAssertTrue(old.closed && target.calls.isEmpty && statuses.all.isEmpty)
        await makeReady(voice)
        try await hold(voice)
        old.push(Server.completed("old", "Delete it."))
        await deliver("p1", "Open Notes.", voice)
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 2)])
        XCTAssertEqual(connections.all.count, 2)
        await voice.abort()
    }

    func testReconnectingBacksOffUntilAConnectionLasts() async throws {
        let voice = await makeKeptVoice(fails: ProviderError.network) { ($0.reconnectAfter, $0.reconnectMost) = (0.02, 0.1) }
        let opened = ContinuousClock.now
        await waitUntil { self.connections.attempts == 6 }
        // 20, 40, 80, 100 and 100 ms between the six.
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - opened, .milliseconds(330))
        var pause = await voice.reconnectPause
        XCTAssertEqual(pause, 0.1)
        connections.error = nil
        await waitUntil { !self.connections.all.isEmpty }
        await makeReady(voice)
        clock.advance(1)
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        pause = await voice.reconnectPause
        XCTAssertEqual(pause, 0, "it had lasted")
        socket = connections.all[1]
        socket.drop()
        await waitUntil { self.connections.all.count == 3 }
        pause = await voice.reconnectPause
        XCTAssertEqual(pause, 0.02)
        await voice.abort()
    }

    /// Asking again would not help, whether the handshake is refused or the service says so later.
    func testAFailureOnlyTheUserCanFixIsNotTriedAgainBeforeTheNextPress() async throws {
        let losses: [(FakeSocket) -> Void] = [ProviderError.unauthorized, .forbidden, .modelNotFound, .quotaExceeded].map { error in { $0.drop(error) } }
            + ["invalid_api_key", "insufficient_quota", "model_not_found"].map { code in { $0.push(Server.error(code)) } }
        for lose in losses {
            resetFakes()
            let voice = await makeKeptVoice()
            lose(socket)
            await waitUntil { self.socket.closed }
            await settle()
            XCTAssertEqual(connections.all.count, 1)
            XCTAssertTrue(statuses.all.isEmpty)

            try await voice.start(continuous: false)
            XCTAssertEqual(connections.all.count, 2)
            await makeReady(voice)
            await voice.cancelSpeaking()
            socket.drop()
            await waitUntil { self.connections.all.count == 3 }
            await voice.abort()
        }
    }

    /// The handshake gives no body, so a 429 cannot tell a used-up quota from a busy moment, nor a 400 say what was wrong.
    func testARefusedHandshakeIsNotTriedAgainBeforeTheNextPress() async throws {
        for error in [ProviderError.rateLimited(retryAfter: nil), .badRequest(status: 400)] {
            for whileConnecting in [false, true] {
                resetFakes()
                let voice = await makeKeptVoice(fails: whileConnecting ? error : nil)
                if !whileConnecting { socket.drop(error) }
                await settle()
                XCTAssertEqual(connections.attempts, 1, "\(error)")
                XCTAssertTrue(statuses.all.isEmpty)
                connections.error = nil
                try await voice.start(continuous: false)
                XCTAssertEqual(connections.attempts, 2, "a press tries again")
                await voice.abort()
            }
        }
    }

    /// The first error says why the connection is gone; a stream that ends after it says nothing new.
    func testTheFirstLossDuringATapDecidesWhetherToReconnect() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        try await voice.start(continuous: false)
        socket.push(Server.error("invalid_api_key"))
        socket.drop()
        await settle()
        await voice.cancelSpeaking()
        await waitUntil { self.socket.closed }
        await settle()
        XCTAssertEqual(connections.all.count, 1)
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertFalse(statuses.all.contains(.failed))
        await voice.abort()
    }

    /// The cancel of a tap waits in line while the microphone opens. The sound that comes first does not make it a hold.
    func testATapWhoseMicrophoneIsSlowToOpenSendsNothing() async throws {
        for lost in [false, true] {
            resetFakes()
            let clock = self.clock!
            let voice = await makeKeptVoice { $0.languages = ["en"] }
            await makeReady(voice)
            audio.onStart = { clock.advance(0.3) }
            try await voice.start(continuous: false)
            if lost {
                socket.drop()
                await settle()
            }
            speak(0.1)
            await settle()
            await tick(voice)
            await voice.cancelSpeaking()
            await settle()
            XCTAssertEqual(socket.sentTypes, ["session.update"], "lost: \(lost)")
            XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)], "lost: \(lost)")
            XCTAssertFalse(statuses.all.contains(.failed) || statuses.all.contains(.speaking), "lost: \(lost)")
            await voice.abort()
        }
    }

    func testAQuickMicrophoneStillAdmitsAHoldAfterTheUsualTime() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        try await voice.start(continuous: false)
        clock.advance(0.15)
        await tick(voice)
        XCTAssertTrue(statuses.all.isEmpty)
        clock.advance(0.06)
        await tick(voice)
        XCTAssertEqual(statuses.all, [.speaking])
        await voice.abort()
    }

    /// Hands-free took the microphone while a sentence was transcribed, gave it back, and the key is held again before that
    /// sentence is back. The old connection says nothing about the microphone of the new hold.
    func testARetiredConnectionIsQuietDuringAHoldOnTheNextKeptOne() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        try await hold(voice)
        await letGo(voice)
        let old = socket!
        await voice.retire()
        XCTAssertFalse(old.closed)
        await voice.keepReady(if: { true })
        XCTAssertEqual(connections.all.count, 2)
        await makeReady(voice)
        let before = statuses.all.count
        try await hold(voice)
        old.push(Server.committed("p1"))
        old.push(Server.completed("p1", "Open Notes."))
        await waitUntil { old.closed }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 2)])
        XCTAssertEqual(Array(statuses.all.dropFirst(before)), [.speaking])
        await voice.abort()
    }

    /// Two holds with different apps before the service is ready, the first one cancelled. When the hints are refused,
    /// none of them goes out later.
    func testRefusedHintsTakeBackEveryHintStillWaiting() async throws {
        let names = Recorder<String>()
        names.add("Notes")
        let voice = await makeKeptVoice { $0.keywords = { names.all } }
        try await voice.start(continuous: false)
        clock.advance(0.4)
        speak(0.4)
        await waitUntil { self.statuses.all == [.speaking] }
        await voice.cancelSpeaking()
        names.add("Slack")
        try await voice.start(continuous: false)
        clock.advance(0.4)
        speak(0.4)
        await waitUntil { self.statuses.all.last == .speaking }
        await voice.finishSpeaking()
        clock.advance(0.16)
        await tick(voice)
        XCTAssertEqual(socket.sentTypes, ["session.update"])
        socket.push(Server.error("unknown_parameter"))
        socket.push(Server.updated)
        await waitUntil { self.count(self.commit) == 1 }
        XCTAssertEqual(count("session.update"), 2, "the first one and the one without hints")
        socket.push(Server.committed("p1"))
        socket.push(Server.completed("p1", "Open Slack."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open Slack.", stillSpeaking: false, ticket: 4)])
        XCTAssertFalse(statuses.all.contains(.failed))
        await voice.abort()
    }

    /// Hands-free says which words to expect at once; a connection kept ready for the key says nothing before a hold.
    func testHandsFreeSendsHintsFirstAndAKeptConnectionABareUpdate() async throws {
        let configure: (inout VoiceOptions) -> Void = { ($0.languages, $0.keywords) = (["en"], { ["Notes"] }) }
        let handsFree = makeVoice(configure)
        try await handsFree.start(continuous: true)
        await waitUntil { self.socket.sent.count == 1 }
        XCTAssertEqual(try transcription(socket.sent[0]).keys.sorted(), ["keywords", "languages", "model"])
        await handsFree.abort()

        resetFakes()
        let kept = await makeKeptVoice(configure)
        await waitUntil { self.socket.sent.count == 1 }
        XCTAssertEqual(try transcription(socket.sent[0]).keys.sorted(), ["delay", "model"])
        await kept.abort()
    }

    func testAPingThatFailsOrIsNotAnsweredEndsTheConnection() async throws {
        for pong in [FakeSocket.Pong.failure, .silence] {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            socket.pong = pong
            clock.advance(15)
            await tick(voice)
            if pong == .silence {
                XCTAssertFalse(socket.closed)
                clock.advance(15)
                await tick(voice)
            }
            await waitUntil { self.connections.all.count == 2 }
            XCTAssertTrue(socket.closed && statuses.all.isEmpty)
            await voice.abort()
        }
    }

    func testAPressTrustsOnlyAConnectionThatGaveASignOfLife() async throws {
        for pong in [FakeSocket.Pong.answer, .silence] {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            socket.pong = pong
            for _ in 0..<2 {
                clock.advance(15)
                if socket.pings == 0 { await tick(voice) }
                await settle()
                if pong == .silence { clock.advance(6); break }
            }
            try await voice.start(continuous: false)
            XCTAssertEqual(connections.all.count, pong == .answer ? 1 : 2)
            XCTAssertEqual(socket.closed, pong == .silence)
            await makeReady(voice)
            try await hold(voice)
            await deliver("p1", "Open Notes.", voice)
            XCTAssertFalse(statuses.all.contains(.failed))
            await voice.abort()
        }
    }

    func testASleptThroughOrExpiringConnectionIsReplacedOnlyBetweenSentences() async throws {
        for reason in ["sleep", "expires_at", "age"] {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            try await hold(voice)
            switch reason {
            case "sleep": slept.advance(60)
            case "expires_at":
                socket.push(#"{"type":"session.updated","session":{"expires_at":\#(Int(Date().timeIntervalSince1970) + 60)}}"#)
            default: clock.advance(3300)
            }
            await settle()
            await tick(voice)
            XCTAssertFalse(socket.closed, "\(reason): the key is down")
            await voice.cancelSpeaking()
            await tick(voice)
            XCTAssertTrue(socket.closed, reason)
            await waitUntil { self.connections.all.count == 2 }
            XCTAssertFalse(statuses.all.contains(.failed))
            await voice.abort()
        }
    }

    func testAPressRightAfterSleepOpensItsOwnConnection() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        slept.advance(10)
        try await voice.start(continuous: false)
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(connections.all.count, 2)
        await voice.abort()
    }

    /// Real timers: the clock is read each time the connection wakes.
    func testAnUnusedConnectionWakesOnlyToAskForASignOfLife() async throws {
        let reads = Recorder<Int>(), socket = self.socket!
        var options = VoiceOptions()
        (options.tick, options.readyTimeout, options.pingEvery) = (0.005, 0.1, 0.1)
        let voice = VoiceInput(target: target, options: options, audio: audio, connect: { socket },
                               clock: { reads.add(1); return labNow() }, onStatus: { _ in })
        await voice.keepReady(if: { true })
        socket.push(Server.updated)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue((2...5).contains(socket.pings), "\(socket.pings)")
        XCTAssertLessThan(reads.all.count, 60, "ticks of 5 ms would have read it about 100 times")
        try await voice.start(continuous: false)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThan(reads.all.count, 60, "a press is followed closely")
        await voice.abort()
    }

    func testAShortPressWhileTheConnectionDropsLosesNothing() async throws {
        for goesOn in [false, true] {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            try await voice.start(continuous: false)
            socket.drop()
            await settle()
            clock.advance(0.1)
            await tick(voice)
            XCTAssertEqual(target.calls, [.hold])
            if goesOn {
                clock.advance(0.1)
                await tick(voice)
                XCTAssertEqual(target.calls, [.hold, .stop], "words were lost")
                XCTAssertEqual(statuses.all.last, .failed)
            } else {
                await voice.cancelSpeaking()
                XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
                XCTAssertFalse(statuses.all.contains(.failed))
            }
            XCTAssertEqual([audio.starts, audio.stops], [1, 1])
            await waitUntil { self.connections.all.count == 2 }
            XCTAssertTrue(socket.closed)
            await voice.abort()
        }
    }

    func testAPressWhileTheConnectionIsReplacedHasExactlyOne() async throws {
        for _ in 0..<40 {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            let connections = self.connections!, old = socket!
            async let press: Void = voice.start(continuous: false)
            old.drop()
            try await press
            // It was still the old one, and the press may go on.
            await voice.cancelSpeaking()
            await waitUntil { old.closed && connections.all.filter { !$0.closed }.count == 1 }
            await settle(0.005)
            XCTAssertEqual(connections.all.filter { !$0.closed }.count, 1)
            XCTAssertFalse(statuses.all.contains(.failed) || target.calls.contains(.stop))
            await makeReady(voice)
            try await hold(voice)
            await deliver("p1", "Open Notes.", voice)
            await voice.abort()
            XCTAssertTrue(connections.all.allSatisfy(\.closed))
        }
    }

    func testAnAbortDuringAPressLeavesNothingOpen() async throws {
        for _ in 0..<40 {
            resetFakes()
            let voice = await makeKeptVoice()
            await makeReady(voice)
            socket.drop()
            async let press: Void = voice.start(continuous: false)
            await voice.abort()
            try? await press
            XCTAssertEqual(audio.starts, audio.stops)
            XCTAssertTrue(connections.all.allSatisfy(\.closed))
        }
        let voice = makeVoice()
        await voice.abort()
        do {
            try await voice.start(continuous: true)
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(audio.starts, audio.stops)
    }

    func testARetiredConnectionIsNotReplacedUntilOneIsWantedAgain() async throws {
        let voice = await makeKeptVoice()
        await makeReady(voice)
        await voice.retire()
        XCTAssertTrue(socket.closed)
        await settle()
        XCTAssertEqual(connections.all.count, 1)
        await voice.keepReady(if: { true })
        XCTAssertEqual(connections.all.count, 2)
        await voice.abort()
    }

    func testAReconnectionThatWaitsIsCalledOff() async throws {
        for reason in ["hands-free", "a rejected key"] {
            resetFakes()
            let voice = await makeKeptVoice { $0.reconnectAfter = 0.1 }
            await makeReady(voice)
            socket.drop()
            await waitUntil { await voice.reconnectPause > 0 }
            if reason == "hands-free" { await voice.retire() } else {
                try await voice.start(continuous: false)
                await voice.cancelSpeaking()
                connections.all[1].drop(ProviderError.unauthorized)
            }
            await settle(0.25)
            XCTAssertEqual(connections.all.count, reason == "hands-free" ? 1 : 2, reason)
            XCTAssertTrue(connections.all.allSatisfy(\.closed), reason)
            await voice.abort()
        }
    }

    func testHintsGoOutBeforeTheSoundOfAHoldAndMayBeRefused() async throws {
        let names = Recorder<String>()
        names.add("Notes")
        let voice = await makeKeptVoice { ($0.languages, $0.keywords, $0.prompt) = (["en", "zh"], { names.all }, "macOS") }
        await makeReady(voice)
        XCTAssertEqual(try transcription(socket.sent[0]).keys.sorted(), ["delay", "model"])
        try await voice.start(continuous: false)
        await voice.cancelSpeaking()
        await settle()
        XCTAssertEqual(count("session.update"), 1, "a tap sends nothing")

        // No app was opened since, and they still have to go out.
        try await hold(voice)
        XCTAssertEqual(socket.sentTypes.prefix(3), ["session.update", "session.update", append])
        XCTAssertEqual(try transcription(socket.sent[1]).keys.sorted(), ["delay", "keywords", "languages", "model", "prompt"])
        socket.push(Server.updated)
        await deliver("p1", "Open Notes.", voice)

        names.add("Slack")
        try await hold(voice)
        XCTAssertEqual(count("session.update"), 3)
        // Without a `param`.
        socket.push(Server.error("invalid_value"))
        await deliver("p2", "Open Slack.", voice)
        try await hold(voice)
        XCTAssertEqual(count("session.update"), 3, "what was refused is not sent again")
        await deliver("p3", "Close it.", voice)
        names.add("Mail")
        try await hold(voice)
        XCTAssertEqual(count("session.update"), 4)
        XCTAssertFalse(socket.closed)
        socket.push(Server.updated)
        socket.push(Server.error("server_error"))
        await waitUntil { self.statuses.all.last == .failed }
        await voice.abort()
    }

    func testATimedOutHoldGivesItsConnectionUp() async throws {
        let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), (clock, statuses) = (self.clock!, self.statuses!)
        var options = VoiceOptions()
        options.tick = 3600
        let voice = VoiceInput(target: target, options: options, audio: audio,
                               connect: { opened.add(1); return sockets[opened.all.count - 1] },
                               clock: { clock.now }, onStatus: { statuses.add($0) })
        sockets.forEach { $0.push(Server.updated) }
        socket = sockets[0]
        try await hold(voice)
        await letGo(voice)
        clock.advance(6)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertEqual(statuses.all.last, .failed)
        XCTAssertTrue(sockets[0].closed)

        socket = sockets[1]
        try await hold(voice)
        sockets[0].push(Server.committed("old"))
        sockets[0].push(Server.completed("old", "Delete it."))
        await letGo(voice)
        socket.push(Server.committed("new"))
        socket.push(Server.completed("new", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 4)])
        await voice.abort()
    }

    func testAnEmptyCommitDoesNotBlameTheSentenceBeforeIt() async throws {
        let voice = makeVoice()
        socket.push(Server.updated)
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.committed("p1"))
        try await hold(voice)
        await letGo(voice)
        socket.push(Server.error("input_audio_buffer_commit_empty"))
        socket.push(Server.completed("p1", "Open Notes."))
        await waitUntil { self.target.calls.count == 4 }
        XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2), .nothing(ticket: 3)])
        await voice.abort()
    }

    /// Hands-free took the microphone while a sentence was transcribed, and the key is pressed again before it is back.
    func testARetiredConnectionLivesUntilItsLastSentenceIsSettled() async throws {
        for lost in [false, true] {
            resetFakes()
            let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), (clock, statuses) = (self.clock!, self.statuses!)
            var options = VoiceOptions()
            options.tick = 3600
            let voice = VoiceInput(target: target, options: options, audio: audio,
                                   connect: { opened.add(1); return sockets[opened.all.count - 1] },
                                   clock: { clock.now }, onStatus: { statuses.add($0) })
            sockets.forEach { $0.push(Server.updated) }
            socket = sockets[0]
            try await hold(voice)
            await letGo(voice)
            weak var old = await voice.currentEngine
            await voice.retire()
            XCTAssertFalse(sockets[0].closed)

            socket = sockets[1]
            try await hold(voice)
            XCTAssertEqual(audio.stops, 1)
            let running = await old?.tasks.count
            XCTAssertEqual(running, 2)
            if lost { sockets[0].drop() } else {
                sockets[0].push(Server.committed("p1"))
                sockets[0].push(Server.completed("p1", "Open Notes."))
            }
            await waitUntil { sockets[0].closed }
            let left = await old?.tasks.count ?? 0
            XCTAssertEqual(left, 0)
            XCTAssertEqual(audio.stops, 1, "the new microphone stays open")
            if lost {
                XCTAssertEqual(target.calls, [.hold, .hold, .stop])
                XCTAssertEqual(statuses.all.last, .failed)
            } else {
                XCTAssertEqual(target.calls, [.hold, .hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2)])
                XCTAssertEqual(statuses.all.last, .speaking, "what the old one says does not hide the new one")
                await letGo(voice)
                socket.push(Server.committed("p2"))
                socket.push(Server.completed("p2", "Then save."))
                await waitUntil { self.submits.count == 2 }
                XCTAssertEqual(submits.last, .submit("Then save.", stillSpeaking: false, ticket: 3))
            }
            await voice.abort()
        }
    }

    func testTheEndOfTheSessionAlsoClosesARetiredConnection() async throws {
        let sockets = [FakeSocket(), FakeSocket()], opened = Recorder<Int>(), clock = self.clock!
        let voice = VoiceInput(target: target, audio: audio, connect: { opened.add(1); return sockets[opened.all.count - 1] },
                               clock: { clock.now }, onStatus: { _ in })
        sockets.forEach { $0.push(Server.updated) }
        socket = sockets[0]
        try await hold(voice)
        await voice.finishSpeaking()
        clock.advance(0.16)
        await voice.retire()
        try await voice.start(continuous: false)
        XCTAssertFalse(sockets[0].closed)
        await voice.abort()
        XCTAssertTrue(sockets[0].closed && sockets[1].closed)
    }

    func testAMicrophoneThatCannotOpenReleasesTheHold() async throws {
        audio.startError = ProviderError.invalidConfig("No microphone.")
        let voice = makeVoice()
        do {
            try await voice.start(continuous: false)
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertTrue(socket.closed)
    }








    /// The talk key is let go of by hand, and until then the user means to speak.
    func testTheHeldTalkKeyIsNotLetGoOfForSilence() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: false)
        socket.push(Server.updated)
        await waitUntil { self.events.all.contains(.connected) }
        speak()
        clock.advance(30)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold])
        await voice.abort()
    }





}
