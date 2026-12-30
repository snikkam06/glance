import AppKit
import LiveBrain
import MacDesktop
import Providers
import SkySteerCore
import XCTest
@testable import SkySteerApp

@MainActor final class AppCapturePrivacyTests: XCTestCase {
    override func setUp() {
        CompatibilitySettings.setHidesFromScreenCapture(false)
        CompatibilitySettings.setHumanizesInput(false)
        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.legacyCompatibilityKey)
        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.previousInputTimingKey)
        CapturePrivacy.setMonitoring(false)
    }

    override func tearDown() {
        CapturePrivacy.setMonitoring(false)
        CompatibilitySettings.setHidesFromScreenCapture(false)
        CompatibilitySettings.setHumanizesInput(false)
        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.legacyCompatibilityKey)
        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.previousInputTimingKey)
    }

    func testCapturePrivacyMarksWindowsAsNotShareableOnlyWhenEnabled() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        CapturePrivacy.apply(to: window)
        XCTAssertEqual(window.sharingType, .readOnly)
        CompatibilitySettings.setHidesFromScreenCapture(true)
        CapturePrivacy.apply(to: window)
        XCTAssertEqual(window.sharingType, .none)
        CompatibilitySettings.setHidesFromScreenCapture(false)
        CapturePrivacy.refresh()
        XCTAssertEqual(window.sharingType, .readOnly)
    }

    func testPreexistingPrivateWindowStaysPrivateAcrossToggle() {
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.sharingType = .none
        for enabled in [false, true, true, false] {
            CompatibilitySettings.setHidesFromScreenCapture(enabled)
            CapturePrivacy.apply(to: window)
            XCTAssertEqual(window.sharingType, .none)
        }
    }

    func testRecoveryWorksWithEveryCaptureAndTimingCombination() {
        let config = ProviderConfig(model: OpenAIModel.astra.id, apiKey: PlanAccess.reference)
        for hidden in [false, true] {
            CompatibilitySettings.setHidesFromScreenCapture(hidden)
            for paced in [false, true] {
                CompatibilitySettings.setHumanizesInput(paced)
                for fullDesktop in [false, true] {
                    let options = LiveBrainRun.sessionOptions(config: config, fullDesktop: fullDesktop)
                    XCTAssertTrue(options.recovers)
                    XCTAssertEqual(options.humanizeInput, paced)
                    XCTAssertEqual(CompatibilitySettings.hidesFromScreenCapture, hidden)
                }
            }
        }
    }

    func testCaptureAndInputSettingsAreIndependentAndLegacyMigratesToBoth() {
        CompatibilitySettings.setHidesFromScreenCapture(true)
        XCTAssertTrue(CompatibilitySettings.hidesFromScreenCapture)
        XCTAssertFalse(CompatibilitySettings.humanizesInput)
        CompatibilitySettings.setHidesFromScreenCapture(false)
        CompatibilitySettings.setHumanizesInput(true)
        XCTAssertFalse(CompatibilitySettings.hidesFromScreenCapture)
        XCTAssertTrue(CompatibilitySettings.humanizesInput)

        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.screenCaptureKey)
        UserDefaults.standard.removeObject(forKey: CompatibilitySettings.inputTimingKey)
        UserDefaults.standard.set(true, forKey: CompatibilitySettings.legacyCompatibilityKey)
        CompatibilitySettings.migrateLegacyIfNeeded()
        XCTAssertTrue(CompatibilitySettings.hidesFromScreenCapture)
        XCTAssertTrue(CompatibilitySettings.humanizesInput)
        XCTAssertNil(UserDefaults.standard.object(forKey: CompatibilitySettings.legacyCompatibilityKey))
    }

    func testPreviousInputTimingKeyMigratesToNaturalInputTiming() {
        let defaults = UserDefaults.standard
        for stored in [true, false] {
            defaults.removeObject(forKey: CompatibilitySettings.inputTimingKey)
            defaults.set(stored, forKey: CompatibilitySettings.previousInputTimingKey)
            XCTAssertEqual(CompatibilitySettings.humanizesInput, stored, "reads the previous key before migration")
            CompatibilitySettings.migrateLegacyIfNeeded()
            XCTAssertEqual(CompatibilitySettings.humanizesInput, stored)
            XCTAssertEqual(defaults.object(forKey: CompatibilitySettings.inputTimingKey) as? Bool, stored)
            XCTAssertNil(defaults.object(forKey: CompatibilitySettings.previousInputTimingKey))
        }
        // A choice already saved under the new key wins over the previous key.
        defaults.set(false, forKey: CompatibilitySettings.inputTimingKey)
        defaults.set(true, forKey: CompatibilitySettings.previousInputTimingKey)
        CompatibilitySettings.migrateLegacyIfNeeded()
        XCTAssertFalse(CompatibilitySettings.humanizesInput)
        XCTAssertNil(defaults.object(forKey: CompatibilitySettings.previousInputTimingKey))
        defaults.removeObject(forKey: CompatibilitySettings.inputTimingKey)
    }

    func testCapturePrivacyMonitoringCatchesWindowsAppearingLater() async throws {
        CompatibilitySettings.setHidesFromScreenCapture(true)
        CapturePrivacy.setMonitoring(true)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        XCTAssertEqual(window.sharingType, .readOnly)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await drainMain()
        XCTAssertEqual(window.sharingType, .none, "a window notification applies immediately")

        // While idle, nothing polls, so a window with no notification of its own stays untouched.
        let idle = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40),
                            styleMask: [.borderless], backing: .buffered, defer: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(idle.sharingType, .readOnly, "idle monitoring does not poll")

        // While a menu is tracking, the short run-loop timer catches transient menu windows.
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        await drainMain()
        let transient = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40),
                                 styleMask: [.borderless], backing: .buffered, defer: true)
        let deadline = Date().addingTimeInterval(0.5)
        while transient.sharingType != .none, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(transient.sharingType, .none, "menu tracking runs the timer")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        await drainMain()

        // Once the menu closes, polling stops again.
        let afterMenu = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40),
                                 styleMask: [.borderless], backing: .buffered, defer: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(afterMenu.sharingType, .readOnly, "polling stops when menu tracking ends")
    }

    func testGlancePanelsAreLeftOutOfScreenSharesWhenEnabled() async {
        CompatibilitySettings.setHidesFromScreenCapture(true)
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()

        var hudPanel: FakePanel!
        let controller = HUDPanelController(model: model, connect: {}, makePanel: {
            hudPanel = FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            return hudPanel
        })
        _ = controller
        XCTAssertEqual(hudPanel.sharingType, .none)

        let annotation = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
        _ = AnnotationPanel(window: annotation)
        XCTAssertEqual(annotation.sharingType, .none)

        let cursorPanel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: true)
        let cursor = GlanceCursor(colors: VisiColors(), window: cursorPanel)
        _ = cursor
        XCTAssertEqual(cursorPanel.sharingType, .none)
        model.endSession()
    }

    func testQuickHideHidesAndRestoresCapsuleAnnotationsAndPointer() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        var hudPanel: FakePanel!
        let controller = HUDPanelController(model: model, connect: {}, makePanel: {
            hudPanel = FakePanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            return hudPanel
        })
        await drainMain()
        XCTAssertTrue(hudPanel.shown)

        controller.toggleOverlaysHidden()
        XCTAssertTrue(controller.overlaysHidden)
        XCTAssertFalse(hudPanel.shown)
        controller.toggleOverlaysHidden()
        XCTAssertFalse(controller.overlaysHidden)
        XCTAssertTrue(hudPanel.shown)

        let annotationPanel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: true)
        let annotation = AnnotationPanel(window: annotationPanel)
        annotation.show([ScreenMark(kind: .point, start: .zero, end: .zero)])
        XCTAssertTrue(annotationPanel.shown)
        annotation.setHidden(true)
        XCTAssertFalse(annotationPanel.shown)
        annotation.setHidden(false)
        XCTAssertTrue(annotationPanel.shown)
        annotation.hide()

        let cursorPanel = FakePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: true)
        let cursor = GlanceCursor(colors: VisiColors(), window: cursorPanel)
        cursor.post(.move(CGPoint(x: 200, y: 200)), home: CGPoint(x: 200, y: 200))
        XCTAssertTrue(cursorPanel.shown)
        cursor.setHidden(true)
        XCTAssertFalse(cursorPanel.shown)
        cursor.setHidden(false)
        XCTAssertTrue(cursorPanel.shown)
        cursor.hide()
        model.endSession()
    }

    func testOpeningSettingsDuringALiveNaturalInputSessionDoesNotStealFocus() async {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        defer { model.endSession() }
        CompatibilitySettings.setHumanizesInput(true)
        var opened: [FocusWindow] = []
        var activations = 0
        let delegate = AppDelegate(model: model, history: TraceModel(folder: "/nonexistent"),
                                   activate: { activations += 1 }, makeWindow: { controller in
            let window = FocusWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                     styleMask: [.titled], backing: .buffered, defer: true)
            window.contentViewController = controller
            opened.append(window)
            return window
        }, openRecordings: {})
        delegate.showHistory()
        XCTAssertEqual(activations, 0, "the task page keeps focus")
        XCTAssertEqual(opened[0].frontedRegardless, 1)
        XCTAssertEqual(opened[0].keyFronted, 0)

        CompatibilitySettings.setHumanizesInput(false)
        CompatibilitySettings.setHidesFromScreenCapture(true)
        delegate.showHistory()
        XCTAssertEqual(activations, 0, "hide from screen capture alone also keeps the task page focused")
        XCTAssertEqual(opened[0].frontedRegardless, 2)
        XCTAssertEqual(opened[0].keyFronted, 0)

        CompatibilitySettings.setHidesFromScreenCapture(false)
        delegate.showHistory()
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(opened[0].keyFronted, 1)
    }

    func testVoiceTestWindowFollowsCapturePrivacy() {
        CompatibilitySettings.setHidesFromScreenCapture(true)
        let window = VoiceTestView.window()
        defer { window.orderOut(nil) }
        XCTAssertEqual(window.sharingType, .none)
    }
}

private final class FocusWindow: NSWindow {
    var frontedRegardless = 0
    var keyFronted = 0

    override func orderFrontRegardless() { frontedRegardless += 1 }
    override func makeKeyAndOrderFront(_ sender: Any?) { keyFronted += 1 }
}
