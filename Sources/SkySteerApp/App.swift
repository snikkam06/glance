import AppKit
import Combine
import LiveBrain
import Providers
import SkySteerCore
import SwiftUI

@main
enum SkySteerMain {
    @MainActor static func main() {
        AppDisplay.runOwnerIfRequested()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if !Set(CommandLine.arguments).isDisjoint(with: ["--check-plan-socket", "--check-plan-steering", "--benchmark-plan", "--benchmark-prompts", "--benchmark-challenges"]) {
            Task {
                print(await SpeedProbe.checkSocket())
                exit(0)
            }
            app.run()
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--benchmark-provider") {
            let values = Array(CommandLine.arguments.dropFirst(flag + 1).prefix { !$0.hasPrefix("--") }) + ["", "", ""]
            Task {
                print(await SpeedProbe.compare(values[0], rounds: Int(values[1]) ?? 1, scene: values[2].isEmpty ? nil : values[2]))
                exit(0)
            }
            app.run()
            return
        }
        if CommandLine.arguments.contains("--check-local-voice") {
            Task {
                print(await LocalVoiceCheck.run())
                exit(0)
            }
            app.run()
            return
        }
        if CommandLine.arguments.contains("--compare-voice") {
            Task {
                await VoiceComparison.synthetic(names: SpeechHints.apps()) { print($0); fflush(stdout) }
                exit(0)
            }
            app.run()
            return
        }
        if CommandLine.arguments.contains("--test-my-voice") {
            app.setActivationPolicy(.regular)
            let window = VoiceTestView.window()
            app.activate(ignoringOtherApps: true)
            withExtendedLifetime(window) { app.run() }
            return
        }
        let delegate = AppDelegate(model: AppModel(backend: SystemBackend()))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Menu bar item, capsule and the few ordinary windows.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model: AppModel
    private var statusItem: NSStatusItem?
    var hud: HUDPanelController?
    private var windows: [String: NSWindow] = [:]
    private var items: [Item: NSMenuItem] = [:]
    private var privacyWatches: Set<AnyCancellable> = []
    private var overlayHotkey: OverlayHotkey?
    private let activate: @MainActor () -> Void
    private let makeWindow: @MainActor (NSViewController) -> NSWindow
    private let openRecordings: () -> Void

    private enum Item: CaseIterable {
        case type, talk, stop, resume, history, record, recordings, settings, quit
    }

    let history: TraceModel
    private var ghostIcon = false

    init(model: AppModel, history: TraceModel? = nil,
         activate: @escaping @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         makeWindow: @escaping @MainActor (NSViewController) -> NSWindow = { NSWindow(contentViewController: $0) },
         openRecordings: (() -> Void)? = nil) {
        self.model = model
        self.history = history ?? TraceModel()
        self.activate = activate
        self.makeWindow = makeWindow
        self.openRecordings = openRecordings ?? { Self.revealRecordings(at: SessionRecorder.defaultFolder) }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CompatibilitySettings.migrateLegacyIfNeeded()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = makeMenu()
        statusItem = item
        CapturePrivacy.apply(to: item.button?.window)
        model.$mode.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateCapturePrivacy() }
            .store(in: &privacyWatches)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateCapturePrivacy() }
            .store(in: &privacyWatches)
        updateCapturePrivacy()
        hud = HUDPanelController(model: model, connect: { [weak self] in self?.showConnect() })
        overlayHotkey = OverlayHotkey { [weak self] in self?.hud?.toggleOverlaysHidden() }
        model.restoreAccess()
        showConnect()
    }

    /// Screen-capture hiding leaves every Glance window out of other apps' shares where supported
    /// and hides the menu-bar icon only while a session can be captured.
    private func updateCapturePrivacy() {
        let ghost = CompatibilitySettings.hidesFromScreenCapture
        if statusItem?.button?.image == nil || ghost != ghostIcon {
            ghostIcon = ghost
            statusItem?.button?.image = VisiAvatar.menuBarImage(ghost: ghost)
        }
        CapturePrivacy.setMonitoring(CompatibilitySettings.hidesFromScreenCapture)
        CapturePrivacy.refresh()
        statusItem?.isVisible = !(CompatibilitySettings.hidesFromScreenCapture && model.mode == .live)
        CapturePrivacy.apply(to: statusItem?.button?.window)
    }

    /// Opening the app from Finder while it runs. The visible-windows flag also counts the capsule, so it is ignored.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model.canTakeTask else {
            showConnect()
            return false
        }
        // The next task is what a connected user came for. While one runs or Talk is on, nothing may take the keyboard.
        if !model.isBusy { hud?.typeTask() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard IndependentWorkspace.needsRestoration || (model.selectedApplication != nil && model.starting)
        else { return .terminateNow }
        model.endSession()
        Task { @MainActor in
            await IndependentWorkspace.finishRestoring()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayHotkey?.stop()
        CapturePrivacy.setMonitoring(false)
        model.endSession()
    }

    // MARK: Menu

    /// Never visible in a menu bar app, but AppKit finds Command-V and the other editing shortcuts here.
    /// With no target, each action goes to the focused field, which decides what it allows.
    private static func makeMainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        return main
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        func add(_ id: Item, _ symbol: String, _ title: String, _ key: String = "", _ action: Selector) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            entry.target = self
            items[id] = entry
            menu.addItem(entry)
        }
        add(.type, "keyboard", "Type a Task", "t", #selector(typeTask))
        add(.talk, "mic", "Talk", "", #selector(talk))
        add(.stop, "stop", "Stop", ".", #selector(stop))
        add(.resume, "play", "Continue", "", #selector(resume))
        menu.addItem(.separator())
        add(.history, "clock.arrow.circlepath", "Task History…", "", #selector(showHistory))
        add(.record, "record.circle", "Record Sessions for Review", "", #selector(toggleRecording))
        add(.recordings, "folder", "Show Recordings in Finder", "", #selector(showRecordings))
        add(.settings, "gearshape", "Settings…", ",", #selector(settings))
        menu.addItem(.separator())
        add(.quit, "power", "Quit Glance", "q", #selector(quit))
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        items[.talk]?.title = model.talking ? "Stop Talking" : model.talkPending ? "Cancel Talk" : "Talk"
        items[.stop]?.isEnabled = model.canStop
        items[.resume]?.isEnabled = model.canContinue
        items[.record]?.state = model.isRecording ? .on : .off
    }

    @objc private func typeTask() { hud?.typeTask() }

    @objc private func talk() {
        guard model.hasLive else { return showConnect() }
        Task { await model.toggleTalk() }
    }

    @objc private func stop() { model.stop() }
    @objc private func resume() { model.continueTask() }
    @objc private func toggleRecording() { model.toggleRecording() }
    @objc private func showRecordings() { openRecordings() }
    @objc private func settings() { showConnect() }

    nonisolated static func revealRecordings(at folder: String, open: (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder) {
            try? manager.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
            chmod(folder, 0o700)
        }
        open(URL(fileURLWithPath: folder, isDirectory: true))
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Windows

    func showConnect() {
        show("connect", title: "Connect a Model",
             ConnectView(model: model, start: { [weak self] in Task { await self?.startFromSetup() } }))
    }

    /// Setup gets out of the way of the target once Execute runs, and stays to say why when it does not.
    func startFromSetup() async {
        guard await model.startExecute() else { return }
        windows["connect"]?.close()
    }

    /// What the local logs say about recent tasks.
    @objc func showHistory() {
        history.reload()
        show("history", title: "Task History",
             TraceHistoryView(history: history, export: { [weak self] in self?.export($0) }))
    }

    /// Saves one task where the user says, and only then. Nothing is sent anywhere.
    private func export(_ task: TraceTask) {
        guard let window = windows["history"] else { return }
        history.problem = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "skysteer-trace.json"
        panel.message = "Saves the times, action names and results of this one task. Nothing is uploaded."
        CapturePrivacy.apply(to: panel)
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try TraceHistory.export(task).write(to: url, options: .atomic) } catch {
                self?.history.problem = "The trace could not be saved there."
            }
        }
    }

    private func show(_ id: String, title: String, _ view: some View) {
        // With natural input timing or screen-capture hiding on, opening Settings or History during
        // a session must not steal focus from the task page. The window still comes forward for an explicit click.
        let preserveTaskFocus = (CompatibilitySettings.humanizesInput || CompatibilitySettings.hidesFromScreenCapture)
            && model.mode == .live
        if !preserveTaskFocus { activate() }
        if let window = windows[id] {
            CapturePrivacy.apply(to: window)
            if window.isMiniaturized { window.deminiaturize(nil) }
            if preserveTaskFocus { window.orderFrontRegardless() }
            else { window.makeKeyAndOrderFront(nil) }
            return
        }
        let host = NSHostingController(rootView: view)
        // Settings draws its own backdrop up under the title bar, and is sized without room for it.
        if id == "connect" { host.safeAreaRegions = [] }
        let window = makeWindow(host)
        CapturePrivacy.apply(to: window)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        if id == "connect" { window.styleMask.insert(.fullSizeContentView) }
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(Theme.background)
        if id == "history" { window.styleMask.insert(.resizable) }
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.delegate = self
        window.center()
        if preserveTaskFocus { window.orderFrontRegardless() }
        else { window.makeKeyAndOrderFront(nil) }
        windows[id] = window
    }

    /// Coming back to Settings, also from System Settings, shows what macOS allows now.
    func windowDidBecomeKey(_ notification: Notification) {
        switch (notification.object as? NSWindow)?.identifier?.rawValue {
        case "connect":
            hud?.state.setupInFront = true
            Task { await model.refreshPermissions() }
        case "history": history.reload()
        default: break
        }
    }

    func windowDidResignKey(_ notification: Notification) { setupLeft(notification) }

    /// Setup may now be behind other windows or gone. A menu bar app has no Dock icon to find it again, so the capsule
    /// takes over.
    private func setupLeft(_ notification: Notification) {
        guard (notification.object as? NSWindow)?.identifier?.rawValue == "connect" else { return }
        hud?.state.setupInFront = false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model.refreshPermissions() }
    }

    func windowWillClose(_ notification: Notification) {
        setupLeft(notification)
        guard let window = notification.object as? NSWindow, let id = window.identifier?.rawValue else { return }
        windows[id] = nil
    }
}
