import XCTest
@testable import Providers

/// A 24 kHz sample clock, without an audio device or recognizer.
final class LocalSpeechTests: XCTestCase {
    private var pause = LocalSpeech.HandsFreePause()

    private func append(_ count: Int, signal: Int16 = 0, started: Bool = true) -> Bool {
        Array(repeating: signal, count: count).withUnsafeBufferPointer { pause.shouldCommit($0, started: started) }
    }

    func testLateFirstPartialCreditsThePauseAlreadyHeard() {
        XCTAssertFalse(append(2400, signal: 1000, started: false))
        // Recognition takes another 250 ms after the last sound. The entire
        // 600 ms pause is still required, with 350 ms left after recognition.
        XCTAssertFalse(append(6000, started: false))
        XCTAssertFalse(append(8399))
        XCTAssertTrue(append(1))
    }

    func testNoWordsCannotCommitOrCreditAnOldNoise() {
        XCTAssertFalse(append(24000, started: false))
        XCTAssertFalse(append(2400, signal: -900, started: false))
        XCTAssertFalse(append(14400, started: false))
        XCTAssertFalse(append(14399))
        XCTAssertTrue(append(1))
    }

    func testShortPauseAndNewSoundRestartTheClock() {
        XCTAssertFalse(append(2400, signal: 551, started: false))
        XCTAssertFalse(append(12000, started: false))
        XCTAssertFalse(append(1, signal: .min))
        XCTAssertFalse(append(14399, signal: 550))
        XCTAssertTrue(append(1))
    }

    func testOnlyQuietAfterTheLastSignalInABufferCounts() {
        let samples: [Int16] = [0, 800, 0, -551, 0, 0, 0]
        XCTAssertFalse(samples.withUnsafeBufferPointer { pause.shouldCommit($0, started: true) })
        XCTAssertFalse(append(14396))
        XCTAssertTrue(append(1))
    }

    func testSegmentsKeepWhatIsFinishedAndReplaceTheRest() {
        var heard = SpeechSegments()
        heard.add("Open", final: false)
        heard.add("Open Notes", final: true)
        heard.add("and", final: false)
        heard.add("and type", final: false)
        XCTAssertEqual(heard.text, "Open Notes and type")
        heard.add(" and type hello", final: true)
        heard.add(".", final: true)
        XCTAssertEqual(heard.text, "Open Notes and type hello.")
    }

    func testSegmentsAddNoSpaceWhereTheLanguageHasNone() {
        var heard = SpeechSegments()
        heard.add("打开", final: true)
        heard.add("备忘录", final: true)
        XCTAssertEqual(heard.text, "打开备忘录")
    }

    func testHintsKeepTheSessionFirstAndStayBounded() {
        XCTAssertEqual(LocalSpeech.merge(["Notes", ""], ["notes", "Figma"]), ["Notes", "Figma"])
        XCTAssertEqual(LocalSpeech.merge(["Notes"], (0..<200).map { "App \($0)" }).count, LocalSpeech.maxHints)
    }

    func testScreenNamesNeverEnterASessionUpdate() async throws {
        var options = VoiceOptions()
        options.localHints = { ["Private label"] }
        let socket = Recorder()
        let voice = VoiceInput(target: Nobody(), options: options, audio: Silent(), connect: { socket }, onStatus: { _ in })
        try await voice.start(continuous: true)
        for _ in 0..<100 where socket.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await voice.abort()
        XCTAssertFalse(socket.sent.isEmpty)
        XCTAssertFalse(socket.sent.contains { $0.contains("Private label") })
    }

    func testWordErrorsIgnoreCaseAndPunctuation() {
        XCTAssertEqual(VoiceComparison.wordErrors("Open Figma, please", "open figma please."), 0)
        XCTAssertEqual(VoiceComparison.wordErrors("Open Figma", "Open Sigma"), 1)
        XCTAssertEqual(VoiceComparison.wordErrors("Open CapCut", ""), 2)
    }

    private final class Recorder: TranscriptionSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        var sent: [String] { lock.withLock { texts } }
        func send(_ text: String) async throws { lock.withLock { texts.append(text) } }
        func receive() async throws -> String { try await Task.sleep(for: .seconds(60)); return "" }
        func close() {}
    }

    private final class Silent: AudioSource, @unchecked Sendable {
        func start() throws -> AsyncStream<Data> { AsyncStream { _ in } }
        func stop() {}
    }

    private final class Nobody: SpeechTarget, @unchecked Sendable {
        let speechTicket = 0
        func holdForSpeech() -> Int? { 0 }
        func submit(_ text: String, stillSpeaking: Bool, ticket: Int?) -> Bool { true }
        func stop(_ reason: String, ticket: Int?) {}
        func heardNothing(ticket: Int?) {}
        func holdAgain(ticket: Int?) -> Int? { ticket }
    }
}
