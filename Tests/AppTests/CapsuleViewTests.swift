import Providers
import SkySteerCore
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The floating pill and status bubble across every session state, drawn in memory.
@MainActor final class CapsuleViewTests: XCTestCase {
    @discardableResult
    private func draw(_ model: AppModel, _ name: String, typing: String? = nil, hovered: HUDControl? = nil) throws -> CGSize {
        let hud = HUDController()
        hud.typing = typing != nil
        hud.text = typing ?? ""
        hud.hoveredControl = hovered
        let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {})
        // The panel rarely has the keyboard, so it is drawn the way a window without it looks.
        let size = try render(view.environment(\.controlActiveState, .inactive), name: "capsule-\(name)-light")
        try render(view.environment(\.controlActiveState, .inactive), dark: true, name: "capsule-\(name)-dark")
        let maxPanelWidth = HUDLayout.maxWidth + HUDLayout.shadowInsets.leading + HUDLayout.shadowInsets.trailing
        XCTAssertGreaterThanOrEqual(size.width, HUDLayout.minSize.width, name)
        XCTAssertLessThanOrEqual(size.width, maxPanelWidth, name)
        return size
    }

    func testDrawsATypedSession() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let first = try draw(model, "1-ready")
        let typing = try draw(model, "2-typing", typing: "Click File in the menu bar.")
        try draw(model, "2b-typing-empty", typing: "")
        model.submitTask("Click File in the menu bar.")
        model.receive(LabEvent(.instruction, run: 1, note: "Click File in the menu bar."), generation: model.generation)
        try draw(model, "3-planning")
        model.receive(LabEvent(.finishedWithoutAction, run: 1, note: "No action was taken. The model replied: “Already open”"),
                      generation: model.generation)
        let after = try draw(model, "4-no-action")
        XCTAssertGreaterThan(after.height, first.height)
        XCTAssertGreaterThan(typing.width, 300, "typing composer has comfortable room for text")
        model.endSession()
        let off = try draw(model, "5-off")
        XCTAssertLessThan(off.height, first.height, "without a session there is no hint about talking")
        model.forgetKey()
        try draw(model, "6-off-needs-setup")
    }

    func testKeyboardTaskPaintsGlanceBesideVisiUntilPointerTakesOver() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        defer { model.endSession() }
        model.receive(LabEvent(.posted, run: 1, verb: "key"), generation: model.generation)
        let hud = HUDController()
        hud.visible = false // Freeze the WebKit animation for both samples.
        let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {})
        let host = NSHostingView(rootView: view.background(Color.black))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        func bluePixels() throws -> Int {
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            var blue = 0
            // Sample the lower right of the avatar, in points, independent of Retina scaling.
            for y in 76..<108 {
                for x in 16..<48 {
                    let px = Int((host.bounds.midX + CGFloat(x)) * scale)
                    if let color = image.colorAt(x: px, y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB),
                       color.blueComponent > 0.7, color.blueComponent - color.redComponent > 0.25 { blue += 1 }
                }
            }
            return blue
        }
        await drainMain()
        let docked = try bluePixels()
        hud.pointerAway = true
        await drainMain()
        let away = try bluePixels()
        XCTAssertGreaterThan(docked - away, 150, "Glance should leave the avatar when the pointer panel appears")
    }

    /// Every other state a real task passes through, with the longest fixed reasons.
    func testDrawsEachStateOfExecute() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        model.submitTask("Export this report as a PDF.")
        let states: [(String, LabEvent)] = [
            ("running", LabEvent(.instruction, run: 1, note: "Export this report as a PDF.")),
            ("checking", LabEvent(.command, run: 1, verb: "click")),
            ("typing", LabEvent(.command, run: 1, verb: "type")),
            ("blocked", LabEvent(.rejected, run: 1, reason: .ownWindow)),
            ("paused", LabEvent(.stopped, run: 1, reason: .takeoverEscape)),
            ("failed", LabEvent(.failed, run: 2, reason: .listeningLost)),
            ("done", LabEvent(.finished, run: 3, note: "Done")),
            ("done-detail", LabEvent(.finished, run: 3, note: "Saved Report.pdf.")),
            ("unverified", LabEvent(.finishedUnverified, run: 4, note: "Everything was sent, but the screen does not show whether it worked.")),
            ("asking", LabEvent(.asked, run: 5, note: "¿Cuál de los dos informes?")),
            ("stopped", LabEvent(.stopped, run: 6, reason: .cancelledByUser)),
        ]
        ServiceSpeed.publish("priority")
        await drainMain()
        for (name, event) in states {
            model.receive(event, generation: model.generation)
            let size = try draw(model, "execute-\(name)")
            if name == "failed" { XCTAssertGreaterThan(size.height, 200, "Make room for the entire recovery message") }
            if name == "blocked" { XCTAssertGreaterThan(size.height, 140, "Never hide a refusal behind hover") }
            if name == "unverified" {
                XCTAssertGreaterThan(size.height, 170, "Show the reason and Continue without hovering")
                let expanded = try draw(model, "unverified-expanded", hovered: .type)
                XCTAssertEqual(expanded.height, size.height, accuracy: 10)
            }
        }
        await model.toggleTalk()
        // Hands-free that hears nothing leaves the Stopped card; sound covers it.
        backend.runs.last?.statuses.last?(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .stopped)
        backend.runs.last?.statuses.last?(.speaking)
        model.receiveAudioLevel(0.11, generation: model.generation)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .listening)
        let listeningSize = try draw(model, "execute-listening")
        let hoverSize = try draw(model, "execute-listening-hover", hovered: .microphone)
        let height = 112 + HUDLayout.shadowInsets.top + HUDLayout.shadowInsets.bottom
        XCTAssertEqual(listeningSize.height, height, accuracy: 1)
        XCTAssertEqual(hoverSize.height, height, accuracy: 1)
        XCTAssertLessThan(listeningSize.width, HUDLayout.composerWidth, "listening pill stays much narrower than the composer")

        await model.toggleTalk()
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey
        key(.voice(.speaking))
        await drainMain()
        model.receiveAudioLevel(0.09, generation: model.generation)
        try draw(model, "execute-holding")
        key(.voice(.unheard))
        key(.voice(.listening))
        await drainMain()
        try draw(model, "execute-unheard")
        key(.needsMicrophone)
        await drainMain()
        XCTAssertNotNil(model.notice)
        try draw(model, "execute-notice")
        model.dismissNotice()
        XCTAssertNil(model.notice)
        model.receive(LabEvent(.answered, run: 7, note: String(repeating: "A long answer. ", count: 20)), generation: model.generation)
        try draw(model, "execute-answered")
    }

    func testReturnSendsAndEscapeClosesTheField() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let hud = HUDController()
        hud.typing = true
        hud.text = "Click File"
        var sent = 0, cancelled = 0
        let field = try focusedEditor(of: HUDView(model: model, hud: hud, type: {}, submit: { sent += 1 }, cancel: { cancelled += 1 }))
        field.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual([sent, cancelled], [0, 1])
        field.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual([sent, cancelled], [1, 1])
    }

    func testDrawsRecordingBadgeWithoutChangingCapsuleSize() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let off = try draw(model, "recording-off")
        model.toggleRecording()
        XCTAssertTrue(model.isRecording)
        let on = try draw(model, "recording-on")
        XCTAssertEqual(on, off, "recording dot sits on the avatar without growing the pill")
    }
}
