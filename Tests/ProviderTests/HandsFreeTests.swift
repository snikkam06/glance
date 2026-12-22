import Foundation
import XCTest
@testable import Providers

/// Hands-free: every piece of sound goes to the service, which says where a sentence starts and ends.
final class HandsFreeTests: XCTestCase {
    private var connections: Connections!
    private var audio: FakeAudio!
    private var target: RecordingTarget!
    private var clock: ManualClock!
    /// Time the Mac has slept.
    private var slept: ManualClock!
    private var statuses: Recorder<VoiceStatus>!
    private var events: Recorder<VoiceEvent>!
    private var levels: Recorder<Double>!

    override func setUp() { resetFakes() }

    private func resetFakes() {
        connections = Connections()
        audio = FakeAudio()
        target = RecordingTarget()
        clock = ManualClock()
        slept = ManualClock()
        statuses = Recorder()
        events = Recorder()
        levels = Recorder()
    }

    /// The connection in use.
    private var socket: FakeSocket { connections.all.last! }

    /// Ticks are driven by hand so every test is deterministic.
    private func makeVoice(_ configure: (inout VoiceOptions) -> Void = { _ in }) -> VoiceInput {
        var options = VoiceOptions()
        (options.tick, options.readyTimeout) = (3600, 3600)
        configure(&options)
        let (connections, clock, slept) = (self.connections!, self.clock!, self.slept!)
        let (statuses, events, levels) = (self.statuses!, self.events!, self.levels!)
        return VoiceInput(target: target, options: options, audio: audio, connect: { try connections.open() },
                          clock: { clock.now }, asleep: { slept.now }, onStatus: { statuses.add($0) }, onEvent: { events.add($0) },
                          onLevel: { levels.add($0) })
    }

    private func openReady(_ configure: (inout VoiceOptions) -> Void = { _ in }) async throws -> VoiceInput {
        let voice = makeVoice(configure)
        try await voice.start(continuous: true)
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        return voice
    }

    private func tick(_ voice: VoiceInput) async { await voice.currentEngine?.tick() }
    private func speak(_ seconds: Double = 0.3) { audio.feed(loud: true, seconds: seconds) }
    private func count(_ type: String, _ socket: FakeSocket? = nil) -> Int { (socket ?? self.socket).sentTypes.filter { $0 == type }.count }
    private let append = "input_audio_buffer.append", commit = "input_audio_buffer.commit"
    private func appends(_ socket: FakeSocket) -> [String] { socket.sent.filter { $0.contains(append) } }
    private func sound(loud: Bool) -> String { TranscriptionProtocol.append(pcm(loud: loud, seconds: 0.05)) }
    private var submits: [RecordingTarget.Call] { target.calls.filter { if case .submit = $0 { return true } else { return false } } }

    /// One sentence, from its start to its transcript.
    private func sentence(_ id: String, _ text: String) async {
        let holds = target.calls.filter { $0 == .hold }.count
        socket.push(Server.speechStarted(id))
        await waitUntil { self.target.calls.filter { $0 == .hold }.count == holds + 1 }
        end(id)
        socket.push(Server.completed(id, text))
    }

    private func end(_ id: String) {
        socket.push(Server.speechStopped(id))
        socket.push(Server.committed(id))
    }

    private func input(_ raw: String) throws -> [String: Any] {
        let update = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        return try XCTUnwrap(((update?["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])
    }

    // MARK: Session

    func testMissingBuffersRetryOnceThenAcceptSilenceAndSignal() async throws {
        let voice = try await openReady { $0.microphoneStartupTimeout = 2 }
        clock.advance(2)
        await tick(voice)
        XCTAssertEqual(audio.starts, 2)
        audio.feed(Data(count: 2400))
        await waitUntil { self.levels.all.count >= 2 }
        clock.advance(3)
        await tick(voice)
        XCTAssertEqual(statuses.all, [.listening])
        speak()
        await waitUntil { self.levels.all.contains { $0 > 0 } }
        clock.advance(3)
        await tick(voice)
        XCTAssertEqual(audio.starts, 2)
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    func testNoBuffersStopsListeningAfterBoundedRetry() async throws {
        let voice = try await openReady { $0.microphoneStartupTimeout = 2 }
        for _ in 0..<2 {
            clock.advance(2)
            await tick(voice)
        }
        XCTAssertEqual(audio.starts, 2)
        XCTAssertEqual(statuses.all.last, .failed)
        await voice.abort()
    }

    func testTheServiceFindsTurnsAndRefusedHintsAreDroppedOnce() async throws {
        let voice = makeVoice {
            ($0.languages, $0.prompt) = (["en", "zh"], "macOS")
            $0.keywords = { ["Notes", "a<b", "微信"] }
        }
        try await voice.start(continuous: true)
        await waitUntil { self.socket.sent.count == 1 }
        let first = try input(socket.sent[0])
        let transcription = try XCTUnwrap(first["transcription"] as? [String: Any])
        XCTAssertEqual(transcription.keys.sorted(), ["keywords", "languages", "model", "prompt"], "no delay: this model refuses it")
        XCTAssertEqual(transcription["model"] as? String, "gpt-transcribe")
        XCTAssertEqual(transcription["keywords"] as? [String], ["Notes", "微信"])
        XCTAssertEqual(first["turn_detection"] as? [String: String], ["type": "semantic_vad", "eagerness": "high"])
        XCTAssertEqual(first["noise_reduction"] as? [String: String], ["type": "near_field"])
        XCTAssertEqual(statuses.all, [.listening])

        // Said before the service has accepted anything: it waits.
        speak()
        await waitUntil { self.levels.all.count == 6 }
        socket.push(Server.error("invalid_value"))
        await waitUntil { self.socket.sent.count == 2 }
        let retry = try input(socket.sent[1])
        XCTAssertEqual((retry["transcription"] as? [String: Any])?.keys.sorted(), ["model"])
        XCTAssertEqual(retry["turn_detection"] as? [String: String], ["type": "semantic_vad", "eagerness": "high"])
        XCTAssertFalse(socket.closed)
        socket.push(Server.updated)
        await waitUntil { self.count(self.append) == 6 }
        XCTAssertEqual(socket.sentTypes.prefix(2), ["session.update", "session.update"])
        socket.push(Server.error("invalid_value"))
        await waitUntil { self.statuses.all.last == .failed }
    }

    /// Quiet or loud, every piece goes out in order. Loudness decides nothing, and nothing is committed by the client.
    func testEverySoundIsStreamedAndOnlyTheServiceStartsASentence() async throws {
        let voice = try await openReady()
        audio.feed(loud: false, seconds: 1)
        speak(1)
        audio.feed(loud: false, seconds: 1)
        await waitUntil { self.count(self.append) == 60 }
        XCTAssertEqual(socket.sentTypes, ["session.update"] + Array(repeating: append, count: 60))
        XCTAssertTrue(target.calls.isEmpty, "loud sound alone holds nothing")
        XCTAssertEqual(levels.all.filter { $0 > 0.1 }.count, 20, "the level meter still follows the microphone")
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    func testTheServiceSaysWhereASentenceStartsAndEnds() async throws {
        let voice = try await openReady()
        speak()
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        let held = target.speechTicket
        XCTAssertEqual(statuses.all.last, .speaking)
        XCTAssertEqual(events.all.filter { $0 == .speechStarted || $0 == .bargeIn }, [.speechStarted])
        socket.push(Server.speechStopped("i1"))
        await waitUntil { self.statuses.all.last == .transcribing }
        socket.push(Server.committed("i1"))
        socket.push(Server.delta("i1", "Open the"))
        await waitUntil { self.events.all.contains(.partial("Open the")) }
        clock.advance(1)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold], "nothing to plan on before the transcript")
        socket.push(Server.completed("i1", "Open the report."))
        await waitUntil { self.submits.count == 1 }
        XCTAssertEqual(target.calls, [.hold, .submit("Open the report.", stillSpeaking: false, ticket: held)])
        XCTAssertEqual(statuses.all, [.listening, .speaking, .transcribing, .listening])
        XCTAssertEqual(count(commit), 0)
        await voice.abort()
    }

    func testFinalsAreDeliveredInSpokenOrderAndLateOnesAreDropped() async throws {
        let voice = try await openReady()
        for id in ["a", "b"] {
            socket.push(Server.speechStarted(id))
            await waitUntil { self.target.calls.count == (id == "a" ? 1 : 2) }
            end(id)
        }
        socket.push(Server.completed("b", "Then save it."))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(submits, [], "a newer sentence waits for the older one")
        socket.push(Server.completed("a", "Open the report."))
        await waitUntil { self.submits.count == 2 }
        XCTAssertEqual(submits, [.submit("Open the report.", stillSpeaking: false, ticket: 2),
                                 .submit("Then save it.", stillSpeaking: false, ticket: 3)])
        socket.push(Server.completed("a", "Duplicate late final."))
        socket.push(Server.completed("x", "Never started here."))
        await waitUntil { self.events.all.filter { $0 == .droppedLate }.count == 2 }
        XCTAssertEqual(submits.count, 2)
        await voice.abort()
    }

    func testMultilingualFinalsReachSubmitByteForByte() async throws {
        for expected in ["打开报告，导出第3页。", "打開檔案，然後 save 3 次！", "¡Abre el archivo café_2026!", "Stop", "取消"] {
            resetFakes()
            let voice = try await openReady()
            await sentence("m1", expected)
            await waitUntil { self.submits.count == 1 }
            XCTAssertEqual(submits, [.submit(expected, stillSpeaking: false, ticket: 2)])
            await voice.abort()
        }
    }

    func testSpeakingAgainIsABargeInWithAFreshHold() async throws {
        let voice = try await openReady()
        await sentence("a", "Zoom in.")
        await waitUntil { self.submits.count == 1 }
        socket.push(Server.speechStarted("b"))
        await waitUntil { self.events.all.contains(.bargeIn) }
        XCTAssertEqual(target.calls.filter { $0 == .hold }.count, 2)
        await voice.abort()
    }

    // MARK: Sentences without words

    func testSoundWithoutAnyWordsLetsGoInsteadOfStopping() async throws {
        let voice = try await openReady()
        await sentence("i1", " ")
        await waitUntil { self.target.calls.count == 2 }
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        XCTAssertTrue(statuses.all.contains(.unheard))
        await voice.abort()
    }

    /// Noise that the service took for a sentence ends with no words while a real one is said, before it or between two.
    func testANoiseTurnDoesNotStopOrLoseTheSentenceAfterIt() async throws {
        let voice = try await openReady()
        for (noise, real, text) in [("n1", "r1", "Open Notes."), ("n2", "r2", "Then close it.")] {
            let holds = target.calls.filter { $0 == .hold }.count
            socket.push(Server.speechStarted(noise))
            end(noise)
            socket.push(Server.speechStarted(real))
            await waitUntil { self.target.calls.filter { $0 == .hold }.count == holds + 2 }
            socket.push(Server.completed(noise, ""))
            await waitUntil { self.events.all.filter { $0 == .empty }.count == (noise == "n1" ? 1 : 2) }
            end(real)
            socket.push(Server.completed(real, text))
            await waitUntil { self.submits.count == (real == "r1" ? 1 : 2) }
        }
        XCTAssertEqual(submits, [.submit("Open Notes.", stillSpeaking: false, ticket: 3),
                                 .submit("Then close it.", stillSpeaking: false, ticket: 5)])
        XCTAssertFalse(target.calls.contains(.stop))
        XCTAssertFalse(target.calls.contains { if case .nothing = $0 { return true } else { return false } },
                       "the newer sentence still holds")
        await voice.abort()
    }

    func testLostWordsStopWhatWasHeld() async throws {
        for ending in ["failed", "missing", "dropped while transcribed"] {
            resetFakes()
            let voice = try await openReady()
            socket.push(Server.speechStarted("i1"))
            await waitUntil { self.target.calls == [.hold] }
            end("i1")
            await waitUntil { self.statuses.all.last == .transcribing }
            switch ending {
            case "failed": socket.push(Server.failed("i1"))
            case "missing":
                clock.advance(4.9)
                await tick(voice)
                XCTAssertEqual(target.calls, [.hold], "not yet")
                clock.advance(0.2)
                await tick(voice)
            default: socket.drop()
            }
            await waitUntil { self.target.calls.last == .stop }
            XCTAssertEqual(submits, [], ending)
            XCTAssertEqual(connections.all.count, 1, "\(ending): words may have been lost, so nothing connects again by itself")
            await voice.abort()
        }
    }

    /// Music and the like: the service keeps the sentence open. What it held goes on after eight seconds.
    func testASentenceThatStaysOpenLetsGoAndItsWordsHoldAgain() async throws {
        XCTAssertEqual(VoiceOptions().releaseAfter, 8)
        for ending in ["words", "empty"] {
            resetFakes()
            let voice = try await openReady()
            socket.push(Server.speechStarted("i1"))
            await waitUntil { self.target.calls == [.hold] }
            clock.advance(7.9)
            await tick(voice)
            XCTAssertEqual(target.calls, [.hold], "not yet")
            clock.advance(0.2)
            await tick(voice)
            XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
            clock.advance(60)
            await tick(voice)
            XCTAssertEqual(target.calls.count, 2, "once for one sentence, however long it stays open")
            end("i1")
            socket.push(Server.completed("i1", ending == "empty" ? "" : "No, the folder"))
            if ending == "empty" {
                await waitUntil { self.events.all.contains(.empty) }
                XCTAssertFalse(target.calls.contains(.stop))
            } else {
                await waitUntil { !self.submits.isEmpty }
                XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2), .again(ticket: 2),
                                              .submit("No, the folder", stillSpeaking: false, ticket: 4)])
            }
            await voice.abort()
        }
    }

    func testTheTimeToLetGoIsAnOption() async throws {
        let voice = try await openReady { $0.releaseAfter = 2 }
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        clock.advance(2)
        await tick(voice)
        XCTAssertEqual(target.calls, [.hold, .nothing(ticket: 2)])
        await voice.abort()
    }

    /// The next sentence has begun by the time the words of the long one come. It holds everything by itself.
    func testWordsOfASentenceThatWasLetGoOfDoNotHoldAgainUnderANewerOne() async throws {
        let voice = try await openReady()
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        clock.advance(8)
        await tick(voice)
        end("i1")
        socket.push(Server.speechStarted("i2"))
        await waitUntil { self.target.calls == [.hold, .nothing(ticket: 2), .hold] }
        socket.push(Server.completed("i1", "No, the folder"))
        await waitUntil { !self.submits.isEmpty }
        XCTAssertEqual(target.calls.last, .submit("No, the folder", stillSpeaking: true, ticket: 2))
        await voice.abort()
    }

    // MARK: Turning it off

    func testTurningOffEndsTheOpenSentenceAndHearsNothingAfter() async throws {
        let voice = try await openReady()
        speak()
        await waitUntil { self.count(self.append) == 6 }
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        await voice.finishSpeaking()
        XCTAssertEqual(audio.stops, 1, "the microphone is closed at once")
        XCTAssertEqual(statuses.all.last, .transcribing)
        await waitUntil { self.socket.sentTypes.last == self.commit }
        speak()
        // What the service still had may look like a new start, or end in an item of its own.
        socket.push(Server.speechStarted("i2"))
        socket.push(Server.committed("i1"))
        end("i3")
        socket.push(Server.completed("i3", "Delete everything."))
        socket.push(Server.completed("i1", "Open the report."))
        await waitUntil { self.statuses.all.last == .off }
        XCTAssertEqual(target.calls, [.hold, .submit("Open the report.", stillSpeaking: false, ticket: 2)])
        XCTAssertEqual(count(append), 6)
        XCTAssertEqual(count(commit), 1)
        XCTAssertTrue(socket.closed)
    }

    /// The service commits the sentence itself just as it is turned off, so the commit sent then finds nothing. That
    /// sentence is still transcribed and delivered.
    func testTurningOffAsTheServiceCommitsItselfStillDeliversTheSentence() async throws {
        for errorFirst in [true, false] {
            resetFakes()
            let voice = try await openReady()
            socket.push(Server.speechStarted("i1"))
            await waitUntil { self.target.calls == [.hold] }
            await voice.finishSpeaking()
            await waitUntil { self.socket.sentTypes.last == self.commit }
            if errorFirst { socket.push(Server.error("input_audio_buffer_commit_empty")) }
            socket.push(Server.speechStopped("i1"))
            socket.push(Server.committed("i1"))
            socket.push(Server.completed("i1", "Open Notes."))
            if !errorFirst { socket.push(Server.error("input_audio_buffer_commit_empty")) }
            await waitUntil { self.statuses.all.last == .off }
            XCTAssertEqual(target.calls, [.hold, .submit("Open Notes.", stillSpeaking: false, ticket: 2)], "\(errorFirst)")
            XCTAssertFalse(events.all.contains(.empty))
            XCTAssertTrue(socket.closed)
        }
    }

    func testTurningOffWaitsOnlyForWhatWasSaid() async throws {
        for moment in ["between sentences", "while transcribed"] {
            resetFakes()
            let voice = try await openReady()
            if moment == "while transcribed" {
                socket.push(Server.speechStarted("i1"))
                await waitUntil { self.target.calls == [.hold] }
                end("i1")
                await waitUntil { self.statuses.all.last == .transcribing }
            }
            await voice.finishSpeaking()
            XCTAssertEqual(audio.stops, 1, moment)
            if moment == "while transcribed" {
                XCTAssertFalse(socket.closed)
                socket.push(Server.completed("i1", "Open Notes."))
            }
            await waitUntil { self.statuses.all.last == .off }
            XCTAssertEqual(submits.count, moment == "while transcribed" ? 1 : 0, moment)
            XCTAssertEqual(count(commit), 0, moment)
            XCTAssertTrue(socket.closed, moment)
        }
    }

    func testNothingArrivesAfterAbort() async throws {
        let voice = try await openReady()
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        await voice.abort()
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(statuses.all.last, .off)
        let sent = socket.sent.count
        end("i1")
        socket.push(Server.completed("i1", "Delete everything."))
        socket.push(Server.speechStarted("i2"))
        speak()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(target.calls, [.hold])
        XCTAssertEqual(socket.sent.count, sent)
    }

    // MARK: Connections

    func testAnExpiringConnectionIsReplacedBetweenSentences() async throws {
        let voice = try await openReady { $0.keywords = { ["Notes"] } }
        speak(2)
        await waitUntil { self.count(self.append) == 40 }
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        clock.advance(3300)
        await tick(voice)
        XCTAssertEqual(connections.all.count, 1, "not while a sentence is said")
        end("i1")
        await waitUntil { self.statuses.all.last == .transcribing }
        await tick(voice)
        XCTAssertEqual(connections.all.count, 1, "nor while it is transcribed")
        socket.push(Server.completed("i1", "Open Notes."))
        await waitUntil { self.submits.count == 1 }
        await tick(voice)
        guard connections.all.count == 2 else { return XCTFail("replaced between sentences") }
        let (old, new) = (connections.all[0], connections.all[1])
        XCTAssertTrue(old.closed)
        await waitUntil { new.sentTypes == ["session.update"] }
        XCTAssertEqual((try input(new.sent[0])["transcription"] as? [String: Any])?["keywords"] as? [String], ["Notes"])
        speak(0.5)
        new.push(Server.updated)
        // Only sound from after the last sentence goes again, then everything after it.
        await waitUntil { self.count(self.append, new) == 10 }
        old.push(Server.speechStarted("late"))
        new.push(Server.speechStarted("i2"))
        await waitUntil { self.target.calls.filter { $0 == .hold }.count == 2 }
        XCTAssertEqual(audio.starts, 1, "the microphone stays as it is")
        XCTAssertEqual(statuses.all, [.listening, .speaking, .transcribing, .listening, .speaking], "the user notices nothing")
        await voice.abort()
    }

    func testALostConnectionIsReplacedOnceWithoutAWord() async throws {
        let voice = try await openReady()
        speak(2)
        await waitUntil { self.count(self.append) == 40 }
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        socket.push(Server.updated)
        await waitUntil { self.count(self.append) == 20 }
        XCTAssertEqual(statuses.all, [.listening])
        await sentence("i1", "Open Notes.")
        await waitUntil { self.submits.count == 1 }

        // Again within five minutes: something is wrong, and the user is told.
        clock.advance(299)
        socket.drop()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(connections.all.count, 2)
        XCTAssertFalse(target.calls.contains(.stop), "nothing was held")
    }

    func testALostConnectionIsReplacedAgainOnlyAfterAWhile() async throws {
        let voice = try await openReady()
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        clock.advance(300)
        socket.drop()
        await waitUntil { self.connections.all.count == 3 }
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    /// A short command just delivered is still within the last second of sound. A new connection never gets it again.
    func testANewConnectionGetsOnlySoundFromAfterTheLastSentence() async throws {
        for replacement in ["expiry", "drop"] {
            resetFakes()
            let voice = try await openReady()
            socket.push(Server.speechStarted("i1"))
            await waitUntil { self.target.calls == [.hold] }
            speak(0.4)
            await waitUntil { self.count(self.append) == 8 }
            socket.push(Server.speechStopped("i1"))
            await waitUntil { self.statuses.all.last == .transcribing }
            socket.push(Server.committed("i1"))
            socket.push(Server.completed("i1", "Stop"))
            await waitUntil { self.submits.count == 1 }
            audio.feed(loud: false, seconds: 0.2)
            await waitUntil { self.count(self.append) == 12 }
            if replacement == "expiry" {
                clock.advance(3300)
                await tick(voice)
            } else {
                socket.drop()
            }
            await waitUntil { self.connections.all.count == 2 }
            let new = socket
            speak(0.1)
            new.push(Server.updated)
            await waitUntil { self.count(self.append, new) == 6 }
            XCTAssertEqual(appends(new), Array(repeating: sound(loud: false), count: 4) + Array(repeating: sound(loud: true), count: 2),
                           "\(replacement): what came after the sentence, then what is newer")
            XCTAssertEqual(submits.count, 1, replacement)
            XCTAssertEqual(statuses.all.last, .listening, replacement)
            await voice.abort()
        }
    }

    /// A Mac that slept has a spent connection; its loss is no reason to give up, and it keeps the one reconnect.
    func testALossAfterSleepIsAReplacementAndKeepsTheReconnect() async throws {
        let voice = try await openReady()
        slept.advance(600)
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        socket.drop()
        await waitUntil { self.connections.all.count == 3 }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        XCTAssertEqual(statuses.all, [.listening])
        // That was the one reconnect.
        socket.drop()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(connections.all.count, 3)
    }

    /// A Mac clock that is far ahead makes the service's expiry look past. Hands-free then keeps its connection
    /// instead of replacing it again and again.
    func testAnExpiryThatLeavesNoTimeDoesNotReplaceAgainAndAgain() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        socket.push(#"{"type":"session.updated","session":{"expires_at":\#(Int(Date().timeIntervalSince1970) + 60)}}"#)
        await waitUntil { await voice.currentEngine?.ready == true }
        for _ in 0..<5 { await tick(voice) }
        XCTAssertEqual(connections.all.count, 1)
        clock.advance(3300)
        await tick(voice)
        XCTAssertEqual(connections.all.count, 2, "still replaced before the hour is over")
    }

    func testAConnectionIsReplacedAfterSleepWithoutALoss() async throws {
        let voice = try await openReady()
        slept.advance(600)
        await tick(voice)
        XCTAssertEqual(connections.all.count, 2)
        XCTAssertTrue(connections.all[0].closed)
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    /// Five minutes since the last reconnect count the time asleep as well.
    func testTimeAsleepCountsTowardTheNextReconnect() async throws {
        let voice = try await openReady()
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        slept.advance(600)
        await tick(voice)
        await waitUntil { self.connections.all.count == 3 }
        socket.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        socket.drop()
        await waitUntil { self.connections.all.count == 4 }
        XCTAssertEqual(statuses.all, [.listening])
        await voice.abort()
    }

    /// Once a newer connection has taken over, nothing that comes from the old one counts.
    func testTheOldConnectionChangesNothingAfterAReplacement() async throws {
        let voice = try await openReady()
        clock.advance(3300)
        await tick(voice)
        await waitUntil { self.connections.all.count == 2 }
        let (old, new) = (connections.all[0], connections.all[1])
        new.push(Server.updated)
        await waitUntil { await voice.currentEngine?.ready == true }
        let current = await voice.currentEngine
        let engine = try XCTUnwrap(current)
        for text in [Server.error("server_error"), Server.speechStarted("x"), Server.completed("x", "Delete everything.")] {
            old.push(text)
            await engine.handle(text, on: 1)
        }
        old.drop()
        await engine.connectionLost(URLError(.networkConnectionLost), on: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(target.calls, [])
        XCTAssertEqual(statuses.all, [.listening])
        XCTAssertEqual(connections.all.count, 2)
        XCTAssertFalse(new.closed)
        await sentence("i1", "Open Notes.")
        await waitUntil { self.submits.count == 1 }
        await voice.abort()
    }

    /// While a new connection is not ready, the sound kept for it is bounded.
    func testTheBacklogOfANewConnectionIsBounded() async throws {
        let voice = try await openReady { $0.maxBacklog = 1 }
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        speak(0.9)
        await waitUntil { self.levels.all.count == 18 }
        XCTAssertEqual(statuses.all, [.listening])
        speak(0.2)
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertTrue(events.all.contains(.failed(.timeout)))
        XCTAssertTrue(connections.all.allSatisfy(\.closed))
        XCTAssertEqual(audio.starts, audio.stops)
        _ = voice
    }

    func testTurningOffWhileANewConnectionIsNotReadyEndsCleanly() async throws {
        let voice = try await openReady()
        socket.drop()
        await waitUntil { self.connections.all.count == 2 }
        await voice.finishSpeaking()
        await waitUntil { self.statuses.all.last == .off }
        let over = Recorder<Bool>()
        Task { await voice.untilOver(); over.add(true) }
        await waitUntil { over.all == [true] }
        XCTAssertTrue(connections.all.allSatisfy(\.closed))
        XCTAssertEqual(audio.starts, audio.stops)
        XCTAssertEqual(target.calls, [])
    }

    func testAReplacementThatDoesNotWorkFails() async throws {
        for failure in ["cannot connect", "lost before ready", "never ready"] {
            resetFakes()
            let voice = try await openReady { $0.readyTimeout = 5 }
            if failure == "cannot connect" { connections.error = URLError(.notConnectedToInternet) }
            socket.drop()
            switch failure {
            case "cannot connect": break
            case "lost before ready":
                await waitUntil { self.connections.all.count == 2 }
                socket.drop()
            default:
                await waitUntil { self.connections.all.count == 2 }
                clock.advance(5)
                await tick(voice)
            }
            await waitUntil { self.statuses.all.last == .failed }
            XCTAssertEqual(connections.attempts, 2, failure)
            XCTAssertTrue(connections.all.allSatisfy(\.closed), failure)
            XCTAssertEqual(audio.starts, audio.stops, failure)
        }
    }

    func testALostConnectionDuringASentenceStopsWhatWasHeld() async throws {
        let voice = try await openReady()
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        socket.drop()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertTrue(events.all.contains(.failed(.streamEnded)))
        XCTAssertEqual(connections.all.count, 1)
        XCTAssertTrue(socket.closed)
        _ = voice
    }

    // MARK: The microphone

    func testAMicrophoneThatStopsOnItsOwnStopsAHandsFreeSessionAndFails() async throws {
        let voice = try await openReady()
        socket.push(Server.speechStarted("i1"))
        await waitUntil { self.target.calls == [.hold] }
        audio.end()
        await waitUntil { self.statuses.all.last == .failed }
        XCTAssertEqual(target.calls, [.hold, .stop])
        XCTAssertTrue(events.all.contains(.failed(.invalidConfig("The microphone stopped."))))
        XCTAssertEqual(levels.all.last, 0)
        XCTAssertTrue(socket.closed)
        _ = voice
    }

    /// Turning it off and replacing the connection both leave the microphone to the engine, so neither fails voice.
    func testAMicrophoneTheEngineClosedOrKeptReportsNothing() async throws {
        for ending in ["turned off", "replaced"] {
            resetFakes()
            let voice = try await openReady()
            speak(0.1)
            if ending == "turned off" {
                socket.push(Server.speechStarted("i1"))
                await waitUntil { self.target.calls == [.hold] }
                await voice.finishSpeaking()
                socket.push(Server.committed("i1"))
                socket.push(Server.completed("i1", "Open Notes."))
                await waitUntil { self.statuses.all.last == .off }
            } else {
                clock.advance(3300)
                await tick(voice)
                await waitUntil { self.connections.all.count == 2 }
                socket.push(Server.updated)
                speak(0.1)
                await waitUntil { self.count(self.append) == 4 }
                XCTAssertEqual(audio.starts - audio.stops, 1, "the microphone stays open")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertFalse(statuses.all.contains(.failed), ending)
            XCTAssertFalse(events.all.contains(.failed(.invalidConfig("The microphone stopped."))), ending)
            await voice.abort()
        }
    }

    func testAudioLevelsStreamAndResetOnClose() async throws {
        let voice = makeVoice()
        try await voice.start(continuous: true)
        speak(0.1)
        await waitUntil { self.levels.all.contains { $0 > 0.1 } }
        await voice.abort()
        XCTAssertEqual(levels.all.last, 0)
    }
}
