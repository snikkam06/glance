import CoreGraphics
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Ending a session must stop it and void anything it still delivers.
@MainActor final class ModeSwitchTests: XCTestCase {
    func testOnlyAnExplicitSelectionCanReturnToTheDesktop() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        // This object is only passed through the fake backend. No screen or input.
        backend.applications = [.current]
        model.selectApplication(.current)
        XCTAssertNil(model.appPreview)
        await model.startExecute()
        backend.runs.first?.previewBytes = Data([1])
        XCTAssertEqual(model.appPreview, Data([1]))
        let request = try XCTUnwrap(backend.liveRequests.first)
        XCTAssertEqual(request.application, .current)
        model.selectApplication(nil)
        XCTAssertEqual(model.selectedApplication, .current)
        model.endSession()
        XCTAssertNil(model.appPreview)
        backend.applications = []
        await model.startExecute()
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(backend.liveRequests.count, 1)
        XCTAssertNotNil(model.notice)
        model.selectApplication(nil)
        await model.startExecute()
        XCTAssertEqual(backend.liveRequests.count, 2)
        XCTAssertNil(backend.liveRequests.last?.application)
        backend.runs.last?.previewBytes = Data([2])
        XCTAssertNil(model.appPreview)
        model.endSession()
    }

    func testChangingTheTargetDuringPermissionChecksVoidsStart() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        backend.holdPermission = .screen
        let request = Task { await model.startExecute() }
        while !backend.isHoldingPermission { await Task.yield() }
        model.selectApplication(.current)
        backend.releasePermission()
        let started = await request.value
        XCTAssertFalse(started)
        XCTAssertTrue(backend.liveRequests.isEmpty)
    }

    func testLosingSelectedAppEndsOnlyItsSessionAndKeepsTheSelection() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        backend.applications = [.current]
        model.selectApplication(.current)
        await model.startExecute()
        model.applicationUnavailable(.current)
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(backend.runs.first?.stops, 1)
        XCTAssertEqual(model.selectedApplication, .current)
        XCTAssertNotNil(model.notice)
        model.selectApplication(nil)
        await model.startExecute()
        model.applicationUnavailable(.current)
        XCTAssertTrue(model.hasLive)
        model.endSession()
    }

    func testAppDisappearingDuringStartCancelsWindowSetupAndShutsDownLateRun() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        backend.applications = [.current]
        model.selectApplication(.current)
        backend.holdLive = true
        let start = Task { await model.startExecute() }
        while !backend.isHoldingLive { await Task.yield() }
        model.applicationUnavailable(.current)
        backend.releaseLive()
        let started = await start.value
        XCTAssertFalse(started)
        XCTAssertTrue(backend.startWasCancelled)
        XCTAssertEqual(backend.runs.first?.shutdowns, 1)
        XCTAssertFalse(model.hasLive)
    }

    func testOldLiveCallbacksAreIgnoredAfterTheSessionEnds() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let old = backend.callbacks[0]
        let oldGeneration = model.generation

        model.endSession()
        await drainMain()
        XCTAssertEqual(backend.runs[0].stops, 1)
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertFalse(model.hasLive)

        old.onEvent(LabEvent(.failed, run: 9, reason: .modelFailed))
        old.onCaptureStopped()
        await drainMain()
        XCTAssertEqual(model.hud.phase, .ready)
        XCTAssertEqual(model.mode, .idle)
        XCTAssertNotEqual(oldGeneration, model.generation)
    }

    func testSessionThatFinishesStartingAfterItWasEndedIsShutDown() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        backend.holdLive = true
        let starting = Task { await model.startExecute() }
        while !backend.isHoldingLive { await Task.yield() }

        model.endSession()
        backend.releaseLive()
        let started = await starting.value
        XCTAssertFalse(started)

        XCTAssertEqual(backend.runs.count, 1)
        XCTAssertEqual(backend.runs[0].shutdowns, 1)
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(model.mode, .idle)
    }

    /// The task, the microphone and the session are three things, each with its own way to end.
    func testTakingOverOrStoppingATaskLeavesTheMicrophoneAlone() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        await model.toggleTalk()
        let run = backend.runs[0]
        for (number, reason) in [Rejection.takeoverEscape, .takeoverKey, .takeoverClick, .takeoverDrag, .takeoverScroll, .cancelledByUser].enumerated() {
            model.receive(LabEvent(.instruction, run: number * 2 + 1, note: "Submit the form"), generation: model.generation)
            model.receive(LabEvent(.stopped, run: number * 2 + 1, reason: reason), generation: model.generation)
            XCTAssertEqual(model.hud.phase, reason.isPause ? .paused : .stopped)
            XCTAssertEqual(model.hud.detail, reason.userText)
            XCTAssertEqual(model.canContinue, reason.isPause)
            XCTAssertEqual(model.canStop, reason.isPause)
            XCTAssertTrue(model.talking)
        }
        model.receive(LabEvent(.instruction, run: 50, note: "Submit the form"), generation: model.generation)
        model.stop()
        XCTAssertTrue(model.talking)
        XCTAssertEqual([run.stops, run.voiceStops, run.shutdowns], [1, 0, 0])
        await model.toggleTalk()
        XCTAssertFalse(model.talking)
        XCTAssertTrue(model.hasLive)
        XCTAssertEqual([run.stops, run.voiceStops, run.shutdowns], [1, 1, 0])
        model.endSession()
        await drainMain()
        XCTAssertFalse(model.hasLive)
        XCTAssertEqual(run.shutdowns, 1)
    }

    func testALostMonitorClosesTheMicrophone() async {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        await model.toggleTalk()
        model.receive(LabEvent(.stopped, run: 1, reason: .listeningLost), generation: model.generation)
        XCTAssertFalse(model.talking)
        XCTAssertEqual(model.hud.phase, .failed)
    }

    func testSupersededStopKeepsListening() async {
        let backend = FakeBackend(environment: ["OPENAI_API_KEY": "voice-key"],
                                  grants: .executeAndTalk)
        let model = AppModel(backend: backend)
        await model.verifyModel()
        await model.startExecute()
        await model.toggleTalk()
        model.receive(LabEvent(.stopped, run: 1, reason: .superseded), generation: model.generation)
        XCTAssertTrue(model.talking)
    }
}
