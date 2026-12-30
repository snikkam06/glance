import AppKit
import XCTest
import SkySteerCore
@testable import SkySteerApp

final class GlanceMotionTests: XCTestCase {
    private let point = CGPoint(x: 850, y: 240)

    func testGazeClickBlinkAndReturn() throws {
        var motion = GlanceMotion(home: .zero, now: 0, reduced: false)
        motion.post(.click(point, count: 1), now: 0)
        let flight = try XCTUnwrap(motion.frame(at: 0.05))
        XCTAssertGreaterThan(flight.gaze.x, 0)
        XCTAssertGreaterThan(flight.gaze.y, 0)
        XCTAssertNil(flight.ripple)
        let click = try XCTUnwrap(motion.frame(at: 0.225))
        XCTAssertEqual(click.tip, point)
        XCTAssertNotNil(click.ripple)
        XCTAssertGreaterThan(click.squash, 0.9)
        let idle = try XCTUnwrap(motion.frame(at: 1))
        XCTAssertNil(idle.ripple)
        XCTAssertGreaterThan(idle.breath, 0)
        XCTAssertLessThan(try XCTUnwrap(motion.frame(at: 3.8)).eyelid, 0.2)
        motion.finish(home: .zero, pause: false, now: 4)
        let returning = try XCTUnwrap(motion.frame(at: 4.1))
        XCTAssertLessThan(returning.tip.x, point.x)
        XCTAssertLessThan(returning.scale, 1)
        XCTAssertNil(motion.frame(at: 4.4))
    }

    func testDragTracksImmediatelyAndPauseStopsInPlace() throws {
        var motion = GlanceMotion(home: .zero, now: 0, reduced: false)
        motion.post(.dragDown(.zero), now: 1)
        motion.post(.dragMove(point), now: 1.01)
        let drag = try XCTUnwrap(motion.frame(at: 1.01))
        XCTAssertEqual(drag.tip, point)
        XCTAssertLessThan(drag.eyelid, 0.6)
        motion.finish(home: .zero, pause: true, now: 1.02)
        let paused = try XCTUnwrap(motion.frame(at: 1.22))
        XCTAssertEqual(paused.tip, point)
        XCTAssertLessThan(paused.eyelid, drag.eyelid)
        XCTAssertLessThan(paused.opacity, 1)
        XCTAssertNil(motion.frame(at: 1.5))
    }

    func testFastCompletionDoesNotSwallowTheClick() throws {
        var motion = GlanceMotion(home: .zero, now: 0, reduced: false)
        motion.post(.click(point, count: 1), now: 0)
        motion.finish(home: .zero, pause: false, now: 0.01)
        XCTAssertNotNil(motion.frame(at: 0.2)?.ripple)
        XCTAssertEqual(motion.frame(at: 0.6)?.tip, point)
        XCTAssertNil(motion.frame(at: 1))
    }

    func testReducedMotionHasNoTravelOrPulse() throws {
        var motion = GlanceMotion(home: .zero, now: 0, reduced: true)
        motion.post(.rightClick(point), now: 0)
        let click = try XCTUnwrap(motion.frame(at: 0))
        XCTAssertEqual(click.tip, point)
        XCTAssertNil(click.ripple)
        motion.finish(home: .zero, pause: false, now: 1)
        XCTAssertNil(motion.frame(at: 1))
    }

    func testImmediateFinishStillShowsMoveAndScrollTargets() throws {
        for reduced in [false, true] {
            for action in [InputAction.move(point), .scroll(point, lines: 3)] {
                var motion = GlanceMotion(home: .zero, now: 0, reduced: reduced)
                motion.post(action, now: 0)
                motion.finish(home: .zero, pause: false, now: 0.001)
                let target = try XCTUnwrap(motion.frame(at: 0.45))
                XCTAssertEqual(target.tip, point)
                XCTAssertNil(target.ripple)
                XCTAssertNil(motion.frame(at: 1))
            }
        }
    }

    func testAnotherScrollAtTheSamePointRenewsVisibility() {
        for reduced in [false, true] {
            var motion = GlanceMotion(home: .zero, now: 0, reduced: reduced)
            motion.post(.move(point), now: 0)
            motion.post(.scroll(point, lines: 1), now: 2)
            motion.finish(home: .zero, pause: false, now: 2.01)
            XCTAssertEqual(motion.frame(at: 2.45)?.tip, point)
            XCTAssertNil(motion.frame(at: 3))
        }
    }

    @MainActor func testPointerPaintsInwardAtDisplayEdges() async throws {
        let display = try XCTUnwrap(NSScreen.screens.first).frame
        let size = CGSize(width: GlanceGlyph.side, height: GlanceGlyph.side)
        let panel = FakePanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let cursor = GlanceCursor(colors: VisiColors(), window: panel)
        defer { cursor.hide() }
        for dx in [-1.0, 1.0] {
            for dy in [-1.0, 1.0] {
                let corner = CGPoint(x: dx < 0 ? display.width - 1 : 1, y: dy < 0 ? display.height - 1 : 1)
                cursor.post(.move(corner), home: corner)
                await drainMain()
                let view = try XCTUnwrap(panel.contentView)
                view.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let scale = CGFloat(image.pixelsWide) / size.width
                for distance in [3.0, 14.0] {
                    let x = Int((GlanceGlyph.inset + distance * dx) * scale)
                    let y = Int((GlanceGlyph.inset + distance * dy) * scale)
                    XCTAssertGreaterThan(image.colorAt(x: x, y: y)?.alphaComponent ?? 0, 0.8, "Corner \(corner)")
                }
                cursor.hide()
            }
        }
    }

    @MainActor func testClickThroughPanelPaintsVisiblePixelsAtTheTarget() async throws {
        let size = CGSize(width: GlanceGlyph.side, height: GlanceGlyph.side)
        let panel = FakePanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let cursor = GlanceCursor(colors: VisiColors(), window: panel)
        defer { cursor.hide() }
        cursor.post(.move(point), home: point)
        await drainMain()
        XCTAssertTrue(panel.shown)
        XCTAssertFalse(panel.isVisible, "The fake panel must never reach the desktop")
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        let top = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        XCTAssertEqual(panel.frame.minX + GlanceGlyph.inset, point.x, accuracy: 1)
        XCTAssertEqual(top - panel.frame.maxY + GlanceGlyph.inset, point.y, accuracy: 1)
        let view = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(view.bounds.size, size)
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / size.width
        func alpha(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
            image.colorAt(x: Int(x * scale), y: Int(y * scale))?.alphaComponent ?? 0
        }
        XCTAssertLessThan(alpha(5, 5), 0.1)
        XCTAssertGreaterThan(alpha(GlanceGlyph.inset + 3, GlanceGlyph.inset + 3), 0.8)
        XCTAssertGreaterThan(alpha(GlanceGlyph.inset + 14, GlanceGlyph.inset + 14), 0.8)
        cursor.hide()
        XCTAssertFalse(panel.shown)
    }

    @MainActor func testEnablingFollowWhileQuickHiddenKeepsNewCursorHidden() async {
        let defaults = UserDefaults.standard, follow = "followMacPointer"
        let hide = CompatibilitySettings.hideCursorDuringLiveSessionKey
        let oldFollow = defaults.object(forKey: follow), oldHide = defaults.object(forKey: hide)
        defer {
            defaults.set(oldFollow, forKey: follow)
            defaults.set(oldHide, forKey: hide)
        }
        defaults.set(false, forKey: follow)
        CompatibilitySettings.setHideCursorDuringLiveSession(false)
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        defer { model.endSession() }
        let panel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let originalView = panel.contentView
        let hud = HUDPanelController(model: model, connect: {}, glanceWindow: panel, makePanel: {
            FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
        })
        await drainMain()
        XCTAssertTrue(panel.contentView === originalView)
        hud.toggleOverlaysHidden()
        defaults.set(true, forKey: follow)
        await drainMain()
        XCTAssertFalse(panel.contentView === originalView, "Following created the cursor while hidden")
        XCTAssertFalse(panel.shown)
        // Use a fixed position even when the Mac pointer is on another display.
        hud.pointerPosted(.move(point))
        await drainMain()
        XCTAssertFalse(panel.shown)
        hud.toggleOverlaysHidden()
        XCTAssertTrue(panel.shown)
    }

    @MainActor func testDisablingPointerAnimationResetsDockAndAllowsReenabling() async throws {
        let key = CompatibilitySettings.hideCursorDuringLiveSessionKey
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        CompatibilitySettings.setHideCursorDuringLiveSession(false)
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        let panel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let hud = HUDPanelController(model: model, connect: {}, glanceWindow: panel, makePanel: {
            FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
        })
        await model.startExecute()
        defer { model.endSession() }
        let send = try XCTUnwrap(backend.callbacks.last).onEvent
        send(LabEvent(.instruction, run: 1))
        hud.pointerPosted(.move(point))
        await drainMain()
        XCTAssertTrue(hud.state.pointerAway)
        XCTAssertTrue(panel.shown)
        hud.setOverlaysHidden(true)
        CompatibilitySettings.setHideCursorDuringLiveSession(true)
        // Restore before the defaults notification reaches the main run loop.
        hud.setOverlaysHidden(false)
        XCTAssertFalse(panel.shown)
        await drainMain()
        XCTAssertFalse(hud.state.pointerAway)
        hud.pointerPosted(.move(point))
        await drainMain()
        XCTAssertFalse(hud.state.pointerAway)
        XCTAssertFalse(panel.shown)
        CompatibilitySettings.setHideCursorDuringLiveSession(false)
        hud.pointerPosted(.move(point))
        await drainMain()
        XCTAssertTrue(panel.shown)
        XCTAssertTrue(hud.state.pointerAway)
    }

    @MainActor func testQueuedFinishCannotHideTheNextTasksPointer() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        let panel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        let controller = HUDPanelController(model: model, connect: {}, glanceWindow: panel, makePanel: {
            FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
        })
        await model.startExecute()
        let send = try XCTUnwrap(backend.callbacks.last).onEvent
        send(LabEvent(.instruction, run: 1))
        send(LabEvent(.finished, run: 1))
        send(LabEvent(.instruction, run: 2))
        controller.pointerPosted(.move(point))
        send(LabEvent(.posted, run: 2, verb: "move"))
        await drainMain()
        XCTAssertTrue(panel.shown)
        XCTAssertTrue(controller.state.pointerAway)
        send(LabEvent(.finished, run: 2))
        await drainMain()
        XCTAssertFalse(controller.state.finishedAtDock, "Avoid a duplicate cursor while returning")
        XCTAssertTrue(panel.shown)
        send(LabEvent(.instruction, run: 3))
        send(LabEvent(.posted, run: 3, verb: "key"))
        send(LabEvent(.finished, run: 3))
        await drainMain()
        XCTAssertFalse(panel.shown)
        XCTAssertTrue(controller.state.finishedAtDock)
        controller.pointerPosted(.move(point))
        model.endSession()
        await drainMain()
        XCTAssertFalse(panel.shown)
        XCTAssertFalse(controller.state.finishedAtDock)
    }
}
