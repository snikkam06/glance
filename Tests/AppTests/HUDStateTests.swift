import CoreGraphics
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

final class HUDStateTests: XCTestCase {
    func testNormalRunWalksThroughStates() {
        var hud = HUDState()
        XCTAssertEqual(hud.title, "Ready")
        hud.apply(LabEvent(.speechStarted, run: 1))
        XCTAssertEqual(hud.phase, .listening)
        hud.apply(LabEvent(.instruction, run: 1, note: "Open the File menu"))
        XCTAssertEqual(hud.phase, .planning)
        XCTAssertTrue(hud.isActive)
        hud.apply(LabEvent(.request, run: 1, turn: 1))
        XCTAssertEqual(hud.phase, .planning)
        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        XCTAssertEqual(hud.phase, .checking)
        hud.apply(LabEvent(.posted, run: 1, turn: 1, verb: "click"))
        XCTAssertEqual(hud.phase, .planning)
        hud.apply(LabEvent(.finished, run: 1, note: "The File menu is open."))
        XCTAssertEqual(hud.phase, .done)
        XCTAssertEqual(hud.detail, "The File menu is open.")
        XCTAssertFalse(hud.isActive)
    }

    func testAnAnswerEndsTheRunAndKeepsTheWholeText() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 1, note: "Summarize this page"))
        let summary = String(repeating: "A long summary line.\n", count: 40)
        hud.apply(LabEvent(.answered, run: 1, note: summary))
        XCTAssertEqual(hud.phase, .answered)
        XCTAssertEqual(hud.title, "Answer")
        XCTAssertEqual(hud.detail, summary)
        XCTAssertFalse(hud.isActive)
        XCTAssertFalse(hud.isResumable)
        hud.voice(listening: true)
        hud.voice(listening: false)
        XCTAssertEqual(hud.detail, summary, "talking does not hide it")
        hud.apply(LabEvent(.instruction, run: 2))
        XCTAssertNil(hud.detail)
    }

    func testStaleRejectionShowsBlockedAndRelooks() {
        var hud = HUDState()
        hud.apply(LabEvent(.command, run: 1, turn: 1, verb: "click"))
        hud.apply(LabEvent(.rejected, run: 1, turn: 1, reason: .staleTarget))
        XCTAssertEqual(hud.title, "Blocked · Re-looking")
        XCTAssertTrue(hud.isActive)
        hud.apply(LabEvent(.request, run: 1, turn: 2))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testTakeoverStaysPausedUntilNewRun() {
        var hud = HUDState()
        hud.apply(LabEvent(.command, run: 3, turn: 1, verb: "click"))
        hud.apply(LabEvent(.stopped, run: 3, reason: .takeoverClick))
        XCTAssertEqual(hud.title, "Paused")
        XCTAssertTrue(hud.isResumable)
        XCTAssertFalse(hud.isActive)

        // Late events from the same run never resume it.
        hud.apply(LabEvent(.request, run: 3, turn: 2))
        hud.apply(LabEvent(.command, run: 3, turn: 2, verb: "click"))
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .paused)

        hud.apply(LabEvent(.instruction, run: 4, note: "Try again"))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testOlderRunEventsAreIgnored() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 5))
        hud.apply(LabEvent(.failed, run: 4, reason: .modelFailed))
        XCTAssertEqual(hud.phase, .planning)
        XCTAssertEqual(hud.run, 5)
    }

    func testFailedRequestNamesItsKind() {
        var hud = HUDState()
        hud.apply(LabEvent(.failed, run: 1, reason: .modelFailed, note: ProviderError.unauthorized.hint))
        XCTAssertEqual(hud.detail, "The provider rejected the API key (401). Check the key in Settings.")
        hud.apply(LabEvent(.failed, run: 2, reason: .modelFailed))
        XCTAssertEqual(hud.detail, Rejection.modelFailed.userText)
    }

    func testSupersededStopIsSilent() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 2))
        hud.apply(LabEvent(.stopped, run: 2, reason: .superseded))
        XCTAssertEqual(hud.phase, .planning)
    }

    func testStopReasonsAreStatedNotShownAsSuccess() {
        var hud = HUDState()
        hud.apply(LabEvent(.failed, run: 1, reason: .maxTurns))
        XCTAssertEqual(hud.phase, .failed)
        XCTAssertEqual(hud.detail, Rejection.maxTurns.userText)

        hud.apply(LabEvent(.stopped, run: 2, reason: .listeningLost))
        XCTAssertEqual(hud.phase, .failed)

        hud.apply(LabEvent(.stopped, run: 3, reason: .cancelled))
        XCTAssertEqual(hud.phase, .stopped)
        XCTAssertFalse(hud.isResumable)
    }

    func testEachWayToTakeOverSaysWhatItWas() {
        var details: Set<String> = []
        for (index, reason) in Rejection.allCases.filter(\.isPause).enumerated() {
            var hud = HUDState()
            hud.apply(LabEvent(index % 2 == 0 ? .stopped : .rejected, run: 1, reason: reason))
            XCTAssertEqual(hud.phase, .paused)
            XCTAssertTrue(hud.isResumable)
            details.insert(hud.detail ?? "")
        }
        XCTAssertEqual(details.count, 7)
    }

    func testATaskThatGoesOnByItselfStaysActiveAndOffersNoContinue() {
        var hud = HUDState()
        hud.apply(LabEvent(.instruction, run: 1, note: "Send it"))
        hud.apply(LabEvent(.recovering, run: 1, note: "Trying another way."))
        XCTAssertEqual(hud.phase, .blocked)
        XCTAssertEqual(hud.detail, "Trying another way.")
        XCTAssertTrue(hud.isActive, "Stop still works")
        XCTAssertFalse(hud.isResumable)
        hud.apply(LabEvent(.request, run: 1, turn: 2))
        XCTAssertEqual(hud.phase, .planning)
        // Esc wins over a late notice.
        hud.apply(LabEvent(.stopped, run: 1, reason: .takeoverEscape))
        hud.apply(LabEvent(.recovering, run: 1, note: "Trying another way."))
        XCTAssertEqual(hud.phase, .paused)
    }

    func testNothingUncertainIsShownAsDone() {
        for (kind, phase) in [(LabEvent.Kind.finishedWithoutAction, HUDState.Phase.noAction), (.finishedUnverified, .unverified), (.asked, .asking)] {
            var hud = HUDState()
            hud.apply(LabEvent(.instruction, run: 1))
            hud.apply(LabEvent(kind, run: 1, note: "Why"))
            XCTAssertEqual(hud.phase, phase)
            XCTAssertNotEqual(hud.title, "Done")
            XCTAssertEqual(hud.detail, "Why")
            XCTAssertFalse(hud.isActive)
            XCTAssertEqual(hud.isResumable, phase == .unverified)
            hud.voice(listening: true)
            XCTAssertEqual(hud.phase, phase, "Talk going on does not hide it")
            hud.apply(LabEvent(.instruction, run: 2))
            XCTAssertEqual(hud.phase, .planning)
        }
        var hud = HUDState()
        hud.apply(LabEvent(.failed, run: 1, reason: .stuck, note: "No such button"))
        XCTAssertEqual(hud.detail, "No such button")
    }

    func testVoiceListeningOnlyWhileIdleOrPlanning() {
        var hud = HUDState()
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .listening)
        hud.voice(listening: false)
        XCTAssertEqual(hud.phase, .ready)
    }

    func testVoiceLeavesAnOpenTaskAsItIs() {
        let events = [LabEvent(.instruction, run: 1, note: "Open Notes"), LabEvent(.command, run: 1, verb: "click"),
                      LabEvent(.rejected, run: 1, reason: .staleTarget)]
        for event in events {
            var hud = HUDState()
            hud.apply(event)
            let before = hud
            hud.voice(listening: true)
            XCTAssertEqual(hud, before)
            hud.voice(listening: false)
            XCTAssertEqual(hud, before)
            XCTAssertTrue(hud.isActive)
        }
    }

    private let resultCards: [(LabEvent, HUDState.Phase, Bool)] = [
        (LabEvent(.failed, run: 1, reason: .maxTurns), .failed, true),
        (LabEvent(.stopped, run: 1, reason: .cancelled), .stopped, false),
    ]

    func testSoundWithoutWordsGivesBackTheCardItCovered() {
        for (event, phase, resumable) in resultCards {
            var hud = HUDState()
            hud.apply(LabEvent(.instruction, run: 1, note: "Open the File menu"))
            hud.apply(event)
            let detail = hud.detail
            XCTAssertNotNil(detail)
            for round in 1...2 {
                hud.voice(listening: true)
                XCTAssertEqual(hud.phase, .listening, "\(phase) round \(round)")
                XCTAssertFalse(hud.isResumable)
                hud.voice(listening: false)
                XCTAssertEqual(hud.phase, phase, "\(phase) round \(round)")
                XCTAssertEqual(hud.detail, detail)
                XCTAssertEqual(hud.isResumable, resumable)
            }
        }
    }

    /// Done shows for a moment and then looks like Ready, so sound without words must not show it again.
    func testSoundWithoutWordsDoesNotBringBackDone() {
        var hud = HUDState()
        hud.apply(LabEvent(.finished, run: 1, note: "The File menu is open."))
        hud.voice(listening: true)
        XCTAssertEqual(hud.phase, .listening)
        hud.voice(listening: false)
        XCTAssertEqual(hud.phase, .ready)
        XCTAssertNil(hud.detail)
    }

    func testAnEventThatChangesNothingKeepsTheCoveredCard() {
        for (event, phase, _) in resultCards {
            var hud = HUDState()
            hud.apply(event)
            let card = hud
            hud.voice(listening: true)
            hud.apply(LabEvent(.stopped, run: 1, reason: .superseded))
            XCTAssertEqual(hud.phase, .listening)
            hud.voice(listening: false)
            XCTAssertEqual(hud, card, "\(phase)")
        }
    }

    func testAnythingWhileListeningDropsTheCoveredCard() {
        let between: [(String, (inout HUDState) -> Void)] = [
            ("instruction", { $0.apply(LabEvent(.instruction, run: 2, note: "Open Notes")) }),
            ("new words", { $0.apply(LabEvent(.speechStarted, run: 2)) }),
            ("late event of the same run", { $0.apply(LabEvent(.waitEnded, run: 1)) }),
            ("stop", { $0.stoppedByUser() }),
            ("failure", { $0.fail("Screen capture stopped.") }),
        ]
        for (event, _, _) in resultCards {
            for (name, step) in between {
                var hud = HUDState()
                hud.apply(event)
                let card = hud
                hud.voice(listening: true)
                step(&hud)
                let after = hud
                hud.voice(listening: false)
                if after.phase == .listening { XCTAssertEqual(hud.phase, .ready, name) } else { XCTAssertEqual(hud, after, name) }
                XCTAssertNotEqual(hud, card, name)
            }
        }
    }

    func testHandsFreeWaitingKeepsFailedAndStoppedCards() {
        var hud = HUDState()
        hud.voiceWaiting()
        XCTAssertEqual(hud.phase, .listening)
        hud.voiceWaiting()
        XCTAssertEqual(hud.phase, .listening)
        for (event, phase, _) in resultCards {
            hud.apply(event)
            hud.voiceWaiting()
            XCTAssertEqual(hud.phase, phase, "turning hands-free on does not hide a card")
            hud.voice(listening: true)
            hud.voiceWaiting()
            XCTAssertEqual(hud.phase, phase)
            XCTAssertEqual(hud.detail, event.reason?.userText)
        }
    }

    func testHandsFreeWaitingShowsListeningOverDone() {
        var hud = HUDState()
        hud.apply(LabEvent(.finished, run: 1, note: "Done."))
        hud.voiceWaiting()
        XCTAssertEqual(hud.phase, .listening)
    }

    func testEveryRejectionHasEnglishText() {
        for reason in Rejection.allCases { XCTAssertFalse(reason.userText.isEmpty) }
    }
}

final class HUDLayoutTests: XCTestCase {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)

    func testPinnedToTopAndCentered() {
        let frame = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible)
        XCTAssertEqual(frame.maxY, visible.maxY - HUDLayout.margin)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
    }

    func testOutOfTheWayAtTheBottom() {
        let frame = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible, atBottom: true)
        XCTAssertEqual(frame.minY, visible.minY + HUDLayout.margin)
        XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
    }

    func testGrowingKeepsTopEdgeAndStaysOnScreen() {
        let small = HUDLayout.frame(for: CGSize(width: 380, height: 60), in: visible)
        let tall = HUDLayout.frame(for: CGSize(width: 380, height: 5000), in: visible)
        XCTAssertEqual(small.maxY, tall.maxY)
        XCTAssertTrue(visible.contains(tall))
        XCTAssertEqual(tall.height, visible.height - 2 * HUDLayout.margin)
    }

    func testNeverZeroSized() {
        for size in [CGSize.zero, CGSize(width: -10, height: -10), CGSize(width: CGFloat.nan, height: .infinity)] {
            let frame = HUDLayout.frame(for: size, in: visible)
            XCTAssertGreaterThanOrEqual(frame.width, HUDLayout.minSize.width)
            XCTAssertGreaterThanOrEqual(frame.height, HUDLayout.minSize.height)
            XCTAssertTrue(visible.contains(frame))
        }
    }

    func testOffsetScreen() {
        let second = CGRect(x: -1200, y: 200, width: 1200, height: 700)
        let frame = HUDLayout.frame(for: CGSize(width: 380, height: 80), in: second)
        XCTAssertTrue(second.contains(frame))
        XCTAssertEqual(frame.maxY, second.maxY - HUDLayout.margin)
    }
}

final class ProviderDraftTests: XCTestCase {
    func testPastedKeyWinsOverEnvironment() throws {
        var draft = ProviderDraft()
        draft.key = "  pasted  "
        let config = try draft.config(environment: ["OPENAI_API_KEY": "from-env"]).get()
        XCTAssertEqual(config.apiKey, "pasted")
        XCTAssertEqual(config.destinationHost, ProviderDraft.host)
        XCTAssertEqual(config.model, ProviderDraft.defaultModel)
    }

    func testEnvironmentKeyIsUsedWhenNothingPasted() throws {
        let config = try ProviderDraft().config(environment: ["OPENAI_API_KEY": "from-env"]).get()
        XCTAssertEqual(config.apiKey, "from-env")
    }

    func testOtherProvidersKeysAreNeverBorrowed() {
        let draft = ProviderDraft()
        XCTAssertTrue(draft.config(environment: ["ANTHROPIC_API_KEY": "x", "OPENAI_API_KEY": "  "])
                      == .failure(.missingKey))
    }

    func testModelIsRequired() {
        var draft = ProviderDraft()
        draft.key = "k"
        draft.model = " "
        XCTAssertTrue(draft.config(environment: [:]) == .failure(.missingModel))
    }
}

extension Result where Success == ProviderConfig, Failure == SetupProblem {
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.failure(a), .failure(b)): return a == b
        default: return false
        }
    }
}
