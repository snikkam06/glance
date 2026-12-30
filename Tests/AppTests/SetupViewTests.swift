import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The one setup view in the states a new user meets.
@MainActor final class SetupViewTests: XCTestCase {
    private func draw(_ model: AppModel, _ name: String, pane: SettingsPane? = nil) throws {
        let view = ConnectView(model: model, start: {}, chosen: pane)
        for dark in [false, true] {
            let size = try render(view, dark: dark, name: "setup-\(name)-\(dark ? "dark" : "light")")
            // One size on every page and in every state, so the window never jumps. It fits a small laptop screen.
            XCTAssertEqual(size, ConnectView.size)
        }
    }

    func testDrawsEachStep() async throws {
        let backend = FakeBackend()
        let first = AppModel(backend: backend)
        await first.refreshPermissions()
        try draw(first, "1-first-launch")
        await first.check(.screen, request: true)
        try draw(first, "2-screen-refused")

        backend.grants = .execute
        await first.refreshPermissions()
        try draw(first, "3-connect")

        backend.visionError = ProviderError.unauthorized
        first.draft.key = "test-key"
        await first.verifyModel()
        try draw(first, "4-wrong-key")

        backend.visionError = nil
        backend.grants = .executeAndTalk
        await first.refreshPermissions()
        await first.verifyModel()
        try draw(first, "5-ready-to-start")

        await first.startExecute()
        try draw(first, "6-running")
        first.draft.effort = .noReasoning
        XCTAssertNotNil(first.notice)
        try draw(first, "7-ended")
        XCTAssertFalse(backend.permissionCalls.contains { $0.0 == .microphone && $0.1 })
    }

    func testDrawsEveryPage() async throws {
        let model = await connectedModel(FakeBackend(grants: .executeAndTalk))
        for pane in SettingsPane.allCases {
            try draw(model, "page-\(pane)", pane: pane)
        }
    }

    func testSubscriptionSetupWithLocalVoice() async throws {
        let model = AppModel(backend: FakeBackend(grants: .executeAndTalk))
        model.draft.plan = true
        await model.refreshPermissions()
        try draw(model, "subscription")
        model.catalog = [PlanModel(slug: model.draft.model, display_name: "GPT-6.1 Terra", visibility: "list")]
        model.draft.connected = true
        try draw(model, "connected")
        await model.verifyModel()
        try draw(model, "connected-general", pane: .general)
    }

    func testDrawsEachModelWithItsEfforts() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        for id in OpenAIModel.offered.map(\.id) + ["custom-model"] {
            model.draft.model = id
            try draw(model, "model-\(id)")
        }
    }

    /// The menu bar shows Visi as a template, so macOS tints it to match a light or dark bar.
    func testTheMenuBarIconIsVisiAsATemplate() throws {
        for (dark, ghost) in [(false, false), (true, false), (false, true), (true, true)] {
            let image = VisiAvatar.menuBarImage(ghost: ghost)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            let bar = Image(nsImage: image).renderingMode(.template).foregroundStyle(.primary)
                .frame(width: 30, height: 24).scaleEffect(4).frame(width: 120, height: 96)
            try render(bar, dark: dark, name: "menu-bar-\(ghost ? "ghost-" : "")\(dark ? "dark" : "light")")
        }
    }

    func testDrawsTheChoiceOfTalkKeys() async throws {
        let model = AppModel(backend: FakeBackend())
        model.talkKey = .rightOption
        for dark in [false, true] {
            try render(VStack(alignment: .leading) { VoicePane(model: model, choosing: true) }.frame(width: 460).padding(), dark: dark,
                       name: "talk-key-choice-\(dark ? "dark" : "light")")
        }
    }

    /// Return checks the model once Mac access is allowed and the key step is open, and never starts a session.
    func testReturnChecksTheModelAndNeverStarts() async throws {
        for checked in [false, true] {
            let backend = FakeBackend(grants: .execute)
            let model = AppModel(backend: backend)
            // With a key there, the password field does not take the keyboard.
            model.draft.key = "test-key"
            await model.refreshPermissions()
            if checked { await model.verifyModel() }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ConnectView(model: model, start: { XCTFail("Return never starts Execute") }))
            window.contentView?.layoutSubtreeIfNeeded()
            await drainMain()
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                       charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertEqual(window.performKeyEquivalent(with: enter), !checked)
            await drainMain()
            XCTAssertEqual(backend.visionCalls, 1)
            XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
            XCTAssertFalse(window.isVisible)
        }
    }

    /// Drawing setup looks at permissions and never asks, checks or sends.
    func testOpeningSetupAsksForNothing() async throws {
        let backend = FakeBackend()
        try draw(AppModel(backend: backend), "opened")
        await drainMain()
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertTrue(backend.primedModels.isEmpty)
    }

    func testTheKeyFieldIsReadyForPaste() async throws {
        let model = AppModel(backend: FakeBackend(grants: .execute))
        await model.refreshPermissions()
        let setup = try focusedEditor(of: ConnectView(model: model, start: {}))
        XCTAssertTrue(setup.editor.delegate is NSSecureTextField)
    }
}
