import AppKit
import Combine
import Carbon
import LiveBrain
import SkySteerCore
import SwiftUI

/// Places the floating pill and its lower bubble: pinned to the top of the visible area, or to the bottom after it moved
/// out of the model's way, centered, never off screen and never 0 x 0.
enum HUDLayout {
    static let maxWidth: CGFloat = 380
    static let composerWidth: CGFloat = 340
    static let statusBubbleMaxWidth: CGFloat = 316
    static let margin: CGFloat = 8
    static let minSize = CGSize(width: 120, height: 40)
    /// Transparent room around the pill and bubble so independent drop shadows are never clipped.
    static let shadowInsets = EdgeInsets(top: 4, leading: 18, bottom: 20, trailing: 18)

    static func frame(for content: CGSize, in visible: CGRect, atBottom: Bool = false) -> CGRect {
        let maxWidth = max(minSize.width, visible.width - 2 * margin)
        let maxHeight = max(minSize.height, visible.height - 2 * margin)
        let width = min(max(content.width.isFinite ? content.width : 0, minSize.width), maxWidth)
        let height = min(max(content.height.isFinite ? content.height : 0, minSize.height), maxHeight)
        let x = min(max(visible.midX - width / 2, visible.minX + margin), visible.maxX - margin - width)
        let y = atBottom ? visible.minY + margin : visible.maxY - margin - height
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    static func maxContentHeight(in visible: CGRect) -> CGFloat {
        max(minSize.height, visible.height - 2 * margin)
    }
}

/// Non-activating panel. It only accepts key status while the user is typing a task.
class HUDPanel: NSPanel {
    var allowsKey = false
    var place: ((CGSize) -> CGRect)?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    // Every resize, including ones the hosting controller makes as content grows, keeps the top edge fixed.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(place?(frameRect.size) ?? frameRect, display: displayFlag, animate: animateFlag)
    }
}

@MainActor final class HUDController: ObservableObject {
    let colors = VisiColors()
    @Published var visible = true
    @Published var typing = false
    @Published var text = ""
    @Published var maxHeight: CGFloat = 600
    /// The answer bubble is on screen.
    @Published var answerOpen = false
    /// The setup window has the keyboard, so it is the way to start and the capsule need not be.
    @Published var setupInFront = false
    /// Pill control currently under the pointer (for tooltip hints in the lower bubble).
    @Published var hoveredControl: HUDControl?
    /// The "Done" status bubble has auto-dismissed after its brief display window.
    @Published var doneDismissed = false
    /// The separate click-through window owns Glance once a pointer action is sent.
    @Published var pointerAway = false
    /// A local shortcut can start and finish between two display refreshes.
    @Published var finishedAtDock = false
}

@MainActor final class HUDPanelController: NSObject, NSWindowDelegate {
    nonisolated static let defaultDoneDisplayDuration: TimeInterval = 2.0

    private let model: AppModel
    private let connect: () -> Void
    private let doneDisplayDuration: TimeInterval
    let state = HUDController()
    private var glance: GlanceCursor?
    private var annotations: AnnotationPanel?
    private lazy var guidance = AnswerGuidance(secureInput: { IsSecureEventInputEnabled() }) { [weak self] marks, first in
        guard let self else { return }
        guard let mark = marks.first, model.mode == .live, model.hud.phase == .answered else {
            annotations?.hide()
            if !state.pointerAway { glance?.hide() }
            return
        }
        if annotations == nil {
            annotations = AnnotationPanel()
            if overlaysHidden { annotations?.setHidden(true) }
        }
        annotations?.show(marks)
        bubble?.avoid(marks)
        guard !model.hidesCursorDuringLiveSession else {
            glance?.hide()
            return
        }
        if glance == nil {
            glance = GlanceCursor(colors: state.colors)
            if overlaysHidden { glance?.setHidden(true) }
        }
        glance?.point(at: mark.target, home: cursorHome, first: first)
    }
    private var cursorHome: CGPoint {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        // Match the tip of the bottom-trailing glyph on the 112-point live avatar.
        let offset = 56 - GlanceGlyph.side + GlanceGlyph.inset
        return CGPoint(x: panel.frame.midX + offset, y: top - panel.frame.maxY + HUDLayout.shadowInsets.top + 56 + offset)
    }
    private let panel: HUDPanel
    private var watches: Set<AnyCancellable> = []
    private var bubble: AnswerBubbleController?
    private var doneDismissTask: Task<Void, Never>?
    private var lastDoneRun: Int?
    /// The capsule moved to the bottom because the model's pointer needed what was under it at the top.
    private(set) var atBottom = false
    /// All floating overlays are temporarily hidden by the global quick-hide shortcut.
    private(set) var overlaysHidden = false

    init(model: AppModel, connect: @escaping () -> Void,
         doneDisplayDuration: TimeInterval = HUDPanelController.defaultDoneDisplayDuration,
         glanceWindow: NSPanel? = nil,
         makePanel: @MainActor (CGRect, NSWindow.StyleMask) -> HUDPanel = {
             HUDPanel(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
         }) {
        self.model = model
        self.connect = connect
        self.doneDisplayDuration = doneDisplayDuration
        panel = makePanel(CGRect(origin: .zero, size: CGSize(width: 220, height: 64)),
                          [.nonactivatingPanel, .borderless])
        super.init()
        if let glanceWindow { glance = GlanceCursor(colors: state.colors, window: glanceWindow) }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The pill, stop button, and lower bubble draw their own shadows cleanly.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("Glance status")
        CapturePrivacy.apply(to: panel)
        panel.delegate = self
        panel.place = { [weak self] size in
            let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return HUDLayout.frame(for: size, in: visible, atBottom: self?.atBottom ?? false)
        }
        let host = NSHostingController(rootView: HUDView(model: model, hud: state, type: { [weak self] in self?.typeTask() },
                                                         submit: { [weak self] in self?.submit() },
                                                         cancel: { [weak self] in self?.cancelTyping() },
                                                         start: { [weak self] in self?.start() }))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        bubble = AnswerBubbleController(model: model, state: state, guidance: guidance) { [weak self] in self?.panel.frame ?? .zero }
        updateMaxHeight()
        let maxPanelWidth = HUDLayout.maxWidth + HUDLayout.shadowInsets.leading + HUDLayout.shadowInsets.trailing
        panel.setContentSize(host.sizeThatFits(in: CGSize(width: maxPanelWidth, height: state.maxHeight)))

        // Off is a state of the capsule, not its absence: without it nothing on screen would lead back to Glance.
        model.$mode.combineLatest(state.$typing, state.$setupInFront).receive(on: RunLoop.main)
            .sink { [weak self] mode, typing, setup in self?.setVisible(mode == .live || typing || !setup) }
            .store(in: &watches)
        // Words typed for one session are never left for the next, which may use another key. Runs at once, not
        // on the next turn of the main loop, so nothing can be sent in between.
        model.$mode.dropFirst().filter { $0 != .live }
            .sink { [weak self] _ in
                self?.guidance.reset()
                self?.discardTyping()
                self?.state.pointerAway = false
                self?.glance?.hide()
                // A new session starts at the top again.
                self?.place(atBottom: false)
            }
            .store(in: &watches)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if model.hidesCursorDuringLiveSession {
                    glance?.hide()
                    if state.pointerAway { state.pointerAway = false }
                } else {
                    updateFollower()
                }
            }
            .store(in: &watches)
        model.capsule = self
        model.$hud.map(\.phase).removeDuplicates().sink { [weak self] phase in
            guard let self else { return }
            if phase != .answered { guidance.dismiss() }
            state.finishedAtDock = phase == .done && !state.pointerAway
            guard let glance else { return }
            switch phase {
            case .paused, .unverified, .failed: glance.finish(home: cursorHome, pause: true)
            case .done, .answered, .noAction, .asking: glance.finish(home: cursorHome, pause: false)
            case .ready, .stopped, .listening: glance.hide()
            case .planning, .checking, .blocked:
                // A new task can start while the previous pointer is still returning.
                if !state.pointerAway { glance.hide() }
                return
            }
            state.pointerAway = false
        }.store(in: &watches)
        model.$hud.combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in self?.scheduleDoneDismiss(hud: hud, isLive: mode == .live) }
            .store(in: &watches)
        model.$hud.map(\.phase).removeDuplicates().combineLatest(model.$starting, state.$typing, state.$doneDismissed)
            .combineLatest(model.$mode, state.$answerOpen.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateFollower() }
            .store(in: &watches)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.guidance.reset() }
            .store(in: &watches)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                self?.guidance.reset()
                self?.updateMaxHeight()
            }
            .store(in: &watches)
    }

    private func updateFollower() {
        let phase = model.hud.phase
        let idle = phase == .ready || phase == .listening || (phase == .done && state.doneDismissed)
            || (phase == .answered && !state.answerOpen)
        let follow = model.hasLive && model.selectedApplication == nil && idle && !state.typing &&
            !state.pointerAway && !model.hidesCursorDuringLiveSession &&
            UserDefaults.standard.bool(forKey: "followMacPointer")
        if follow, glance == nil { glance = GlanceCursor(colors: state.colors) }
        glance?.followMouse(follow)
    }

    /// Type a Task, from the capsule or the menu. Opens the field only; nothing is sent until the user presses Send.
    func typeTask() {
        if overlaysHidden { setOverlaysHidden(false) }
        guard model.canTakeTask else {
            model.dismissFailure()
            return connect()
        }
        // An open field has already warmed up the connection.
        if !state.typing { model.primeForTask() }
        model.pauseForTyping()
        beginTyping()
    }

    /// Start Now, pressed on the capsule. Setup opens when something is still missing, and says what.
    func start() {
        Task {
            if await !model.startExecute(), model.mode == .idle { connect() }
        }
    }

    private func beginTyping() {
        state.typing = true
        panel.allowsKey = true
        setVisible(true)
        panel.makeKeyAndOrderFront(nil)
    }

    func submit() {
        let sentAt = nowMs()
        let text = state.text
        state.text = ""
        state.typing = false
        yieldFocus()
        model.submitTask(text, sentAt: sentAt)
    }

    /// Closes the field and keeps what was typed for the next time it opens.
    func cancelTyping() {
        state.typing = false
        yieldFocus()
    }

    private func discardTyping() {
        state.text = ""
        guard state.typing else { return }
        cancelTyping()
    }

    /// Hands the keyboard back to the app the user was in, without activating Glance.
    private func yieldFocus() {
        panel.allowsKey = false
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private func place(atBottom: Bool) {
        guard self.atBottom != atBottom else { return }
        self.atBottom = atBottom
        panel.setFrame(panel.frame, display: true)
    }

    private func setVisible(_ visible: Bool) {
        state.visible = visible
        if visible {
            panel.setFrame(panel.frame, display: true)
            if !overlaysHidden { panel.orderFrontRegardless() }
        } else {
            state.hoveredControl = nil
            panel.orderOut(nil)
        }
    }

    /// Hides or restores every floating overlay without changing any task, answer or guidance state.
    func toggleOverlaysHidden() {
        setOverlaysHidden(!overlaysHidden)
    }

    func setOverlaysHidden(_ hidden: Bool) {
        guard overlaysHidden != hidden else { return }
        overlaysHidden = hidden
        if hidden {
            panel.orderOut(nil)
            bubble?.setHidden(true)
            annotations?.setHidden(true)
            glance?.setHidden(true)
        } else {
            if state.visible {
                if state.typing {
                    panel.allowsKey = true
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    panel.orderFrontRegardless()
                }
            }
            bubble?.setHidden(false)
            annotations?.setHidden(false)
            glance?.setHidden(false, restoreMotion: !model.hidesCursorDuringLiveSession)
        }
    }

    private func updateMaxHeight() {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        state.maxHeight = HUDLayout.maxContentHeight(in: visible)
        panel.setFrame(panel.frame, display: true)
    }

    private func scheduleDoneDismiss(hud: HUDState, isLive: Bool) {
        guard isLive, hud.phase == .done else {
            doneDismissTask?.cancel()
            doneDismissTask = nil
            lastDoneRun = nil
            if state.doneDismissed { state.doneDismissed = false }
            return
        }
        guard lastDoneRun != hud.run else { return }
        lastDoneRun = hud.run
        doneDismissTask?.cancel()
        state.doneDismissed = false
        let run = hud.run
        let delayNanos = UInt64(max(0, doneDisplayDuration) * 1_000_000_000)
        doneDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            guard self.model.mode == .live, self.model.hud.phase == .done, self.model.hud.run == run else { return }
            self.state.doneDismissed = true
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if state.typing, state.text.isEmpty { state.typing = false }
    }
}

struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var hud: HUDController
    let type: () -> Void
    let submit: () -> Void
    let cancel: () -> Void
    var start: () -> Void = {}

    @FocusState private var fieldFocused: Bool

    private var presentation: HUDPresentation {
        HUDPresentation.make(
            hud: model.hud,
            mode: model.mode,
            starting: model.starting,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            microphoneRefused: model.wasRefused(.microphone),
            voiceAvailable: model.supportsVoice,
            voiceActivity: model.voiceActivity,
            isRecording: model.isRecording,
            notice: model.notice,
            talkHint: model.talkHint,
            talkKeyName: model.talkKey.name,
            typing: hud.typing,
            answerOpen: hud.answerOpen,
            doneDismissed: hud.doneDismissed,
            pointerAway: hud.pointerAway,
            finishedAtDock: hud.finishedAtDock,
            canContinue: model.canContinue,
            hovered: hud.hoveredControl
        )
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var pinned = false
    @State private var preview: VisiState.Preview?

    var body: some View {
        let state = presentation
        let expanded = state.showsLiveControls && (hovering || pinned || hud.typing || hud.hoveredControl != nil)
        VStack(spacing: 5) {
            HStack(spacing: 0) {
                if expanded {
                    HStack(spacing: 4) {
                        typeControl
                        microphoneControl(state)
                    }
                    .padding(4)
                    .hudGlass(in: Capsule())
                    .transition(wingTransition(from: .trailing))
                }
                agent(state)
                    .overlay(alignment: .bottomTrailing) {
                        if state.showsDockedCursor {
                            GlanceGlyph(pose: .init(tip: .zero), palette: hud.colors.palette)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: state.showsDockedCursor ? .bottomLeading : .bottomTrailing) {
                        if model.talking && !expanded {
                            VisiMicBadge().padding(15).allowsHitTesting(false)
                        }
                    }
                if expanded {
                    HStack(spacing: 4) {
                        stopControl
                        endSessionControl
                    }
                    .padding(4)
                    .hudGlass(in: Capsule())
                    .transition(wingTransition(from: .leading))
                }
            }
            .fixedSize()
            .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.08), value: expanded)
            .zIndex(1)
            if state.showsCaption {
                VStack(spacing: 0) {
                    caption(state)
                    if let bubble = state.bubble { statusBubble(bubble, expanded: expanded) }
                }
                .hudGlass(in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .padding(.top, -11)
            } else if !state.showsLiveControls && !model.starting {
                Button(model.canStart ? "Start Now" : "Open Settings", action: model.canStart ? start : type)
                    .buttonStyle(PillButtonStyle(kind: .primary))
                    .help(model.canStart ? "Glance clicks and types without asking. Esc takes over." : "Finish setting up Glance.")
                    .shadow(color: .black.opacity(0.24), radius: 4, y: 2)
            }
            if hud.typing { composerBubble }
        }
        .contentShape(Rectangle())
        .overlay { HUDHoverCursorArea(pointingHand: false) { hovering = $0 } }
        .onChange(of: state.showsLiveControls) { _, live in
            if !live {
                pinned = false
                hud.hoveredControl = nil
            }
        }
        .modifier(VisiTheme(colors: hud.colors))
        .environment(\.colorScheme, .dark)
        .fixedSize(horizontal: false, vertical: true)
        .padding(HUDLayout.shadowInsets)
        .frame(minWidth: HUDLayout.minSize.width, maxHeight: hud.maxHeight, alignment: .top)
        .onDisappear {
            hud.hoveredControl = nil
            hovering = false
        }
    }

    private func wingTransition(from anchor: UnitPoint) -> AnyTransition {
        reduceMotion ? .identity : .scale(scale: 0.72, anchor: anchor).combined(with: .opacity)
    }

    private func agent(_ state: HUDPresentation) -> some View {
        let action = model.avatarAction
        return Button {
            switch action {
            case .settings, .type: type()
            case .listen, .mute, .cancel:
                Task { [generation = model.generation] in
                    guard generation == model.generation, action == model.avatarAction else { return }
                    await model.toggleTalk()
                }
            case .held: break
            }
        } label: {
            VisiAvatar(activity: model.voiceActivity == .speaking ? .listening : state.activity, size: state.showsLiveControls ? 112 : 92,
                       level: model.audioLevel, animate: hud.visible, expression: state.expression, preview: preview,
                       behavior: state.showsLiveControls && hud.visible ? model.behavior : nil,
                       speaking: model.voiceActivity == .speaking)
                .shadow(color: .black.opacity(0.33), radius: 5, y: 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.starting || action == .held)
        .accessibilityLabel("Visi, " + action.rawValue)
        .help(action.rawValue)
        .expireVisiPreview($preview)
        .onChange(of: state.activity) { preview = nil }
        .contextMenu {
            VisiPreviewMenu(preview: $preview)
            if state.showsLiveControls {
                Button(pinned ? "Unpin controls" : "Pin controls") { pinned.toggle() }
            }
        }
        .overlay(alignment: .topTrailing) {
            if state.showsRecordingDot {
                Circle().fill(Color.red).frame(width: 9, height: 9)
                    .overlay(Circle().stroke(.black, lineWidth: 1.5))
                    .accessibilityLabel("Recording for review")
            }
        }
    }

    private func caption(_ state: HUDPresentation) -> some View {
        HStack(spacing: 7) {
            if state.microphoneActive || state.microphonePending {
                Image(systemName: state.microphonePending ? "ellipsis" : "mic.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel(state.microphonePending ? "Microphone requested" : "Microphone on")
            }
            if hud.typing {
                Text(model.hud.phase == .asking ? "Reply" : "Compose")
            } else if case let .status(label, _, tone, _) = state.bubble {
                Text(label).foregroundStyle(tone == .accent ? .white : HUDGlassStyle.toneColor(tone))
            } else {
                if state.activity == .listening {
                    Text("Listening")
                } else if model.avatarAction == .listen {
                    Text("Click for hands-free")
                } else if model.avatarAction == .type {
                    Text("Click to type")
                } else {
                    Text("Ready")
                }
            }
        }
        .font(.system(size: 13, weight: .medium, design: .rounded))
        .foregroundStyle(.white)
        .lineLimit(1)
        .padding(.horizontal, 13)
        .frame(minWidth: 87, minHeight: 31)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var stopControl: some View {
        HUDCircleButton(label: "Stop task",
                        isDisabled: !model.canStop, action: model.stop) {
            Image(systemName: "stop.fill").font(.system(size: 12))
        }
        .help("Stop task")
    }

    private var typeControl: some View {
        let label = HUDPresentation.controlHint(
            .type,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            talkKeyName: model.talkKey.name
        )
        return HUDCircleButton(
            label: label,
            hint: "Opens a text field. Nothing is sent until you press Send.",
            selected: hud.typing,
            isDisabled: model.starting,
            onHover: { setHover(.type, $0) },
            action: { hud.typing ? cancel() : type() }
        ) {
            Image(systemName: "keyboard")
                .font(.system(size: 13, weight: .medium))
        }
    }

    private func microphoneControl(_ viewModel: HUDPresentation) -> some View {
        let label = HUDPresentation.controlHint(
            .microphone,
            hud: model.hud,
            talking: model.talking,
            holding: model.holding,
            talkPending: model.talkPending,
            voiceAvailable: model.supportsVoice,
            talkKeyName: model.talkKey.name
        )
        return HUDCircleButton(
            label: label,
            hint: !model.supportsVoice ? AppModel.localVoiceNotice : viewModel.microphoneActive ? nil : "Or hold \(model.talkKey.name) to talk.",
            selected: viewModel.microphoneActive,
            onHover: { setHover(.microphone, $0) },
            action: { Task { await model.toggleTalk() } }
        ) {
            Image(systemName: viewModel.microphonePending ? "ellipsis" : viewModel.microphoneActive ? "mic.fill" : "mic.slash")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityHidden(true)
        }
    }

    private var endSessionControl: some View {
        HUDCircleButton(
            label: "End Session",
            hint: "Turns Execute off and stops screen capture.",
            onHover: { setHover(.endSession, $0) },
            action: model.endSession
        ) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.82))
        }
    }

    // MARK: Lower Bubble

    private var composerBubble: some View {
        HStack(spacing: 8) {
            TextField("Type a task", text: $hud.text, prompt: Text(model.hud.phase == .asking ? "Type your answer" : "What should I do?").foregroundColor(.white.opacity(0.65)))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($fieldFocused)
                .onSubmit { if !hud.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { submit() } }
                .onExitCommand(perform: cancel)
                .onAppear { fieldFocused = true }
                .padding(.leading, 8)
                .foregroundStyle(.white)
            Button(action: submit) {
                VisiSendIcon()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Send")
            .disabled(hud.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(7)
        .frame(width: HUDLayout.composerWidth)
        .hudGlass(in: Capsule())
    }

    @ViewBuilder
    private func statusBubble(_ content: HUDBubbleContent, expanded: Bool) -> some View {
        switch content {
        case .hint(let text):
            if expanded {
                Text(text)
                    .font(Theme.body)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        case .status(_, let detail, _, let action):
            // Keep rapid screen checks compact. Hover or pin for the action detail.
            let compact = !expanded && model.hud.routineDetail
            if !compact, detail != nil || action != nil {
                VStack(spacing: 9) {
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(Theme.body)
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(model.hud.isResumable ? nil : 5)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let action { bubbleActionButton(action) }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 11)
                // Fix the wrapping width before measuring the hosting window's ideal height.
                .frame(width: detailWidth(detail, action: action))
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detailWidth(_ detail: String?, action: HUDBubbleAction?) -> CGFloat {
        let line = ((detail ?? "") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        return min(HUDLayout.statusBubbleMaxWidth, max(action == nil ? 135 : 176, ceil(line.width) + 32))
    }

    @ViewBuilder
    private func bubbleActionButton(_ action: HUDBubbleAction) -> some View {
        switch action {
        case .continueTask:
            Button(action.title, action: model.continueTask)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .answer:
            Button(action.title, action: type)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .openSettings:
            Button(action.title, action: type)
                .buttonStyle(PillButtonStyle(kind: .primary))
        case .dismissNotice:
            Button(action.title, action: model.dismissNotice)
                .buttonStyle(PillButtonStyle(kind: .secondary))
        }
    }

    private func setHover(_ control: HUDControl, _ inside: Bool) {
        if inside {
            hud.hoveredControl = control
        } else if hud.hoveredControl == control {
            hud.hoveredControl = nil
        }
    }
}

extension HUDPanelController: LiveCapsule {
    /// Nil while the user is typing a task into it: it stays where they are working.
    var windowID: Int? { panel.isVisible && !state.typing ? panel.windowNumber : nil }

    func moveAside() { place(atBottom: !atBottom) }

    func prepareGuidance(_ marks: [ScreenMark], run: Int, frame: LiveFrame, frames: LiveFrameSource) {
        guard model.mode == .live, run >= model.hud.run else { return }
        guidance.prepare(marks, run: run, frame: frame, frames: frames)
    }

    func pointerPosted(_ action: InputAction) {
        guard model.mode == .live else { return }
        // Match the main-queue delivery of task events. An earlier task's queued
        // finish must not send this task's just-posted pointer home.
        DispatchQueue.main.async { [weak self, generation = model.generation] in
            guard let self, model.generation == generation, model.mode == .live,
                  model.hud.phase != .stopped else { return }
            guard !model.hidesCursorDuringLiveSession else { return }
            if glance == nil {
                glance = GlanceCursor(colors: state.colors)
                if overlaysHidden { glance?.setHidden(true) }
            }
            glance?.post(action, home: cursorHome)
            if !state.pointerAway { state.pointerAway = true }
        }
    }
}
