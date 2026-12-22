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
}
