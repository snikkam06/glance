import AppKit
import LiveBrain
import SkySteerCore
import SwiftUI

/// Where Glance works and how it goes about a task.
struct GeneralPane: View {
    @ObservedObject var model: AppModel
    let show: (SettingsPane) -> Void
    @AppStorage("liveMode") private var liveMode = true
    @AppStorage("adaptiveReasoning") private var adaptiveReasoning = false
    @AppStorage("alignMenuPointer") private var alignMenuPointer = true
    @AppStorage("followMacPointer") private var followMacPointer = false
    @AppStorage(CompatibilitySettings.hideCursorDuringLiveSessionKey) private var hideCursorDuringLiveSession = false
    @State private var apps: [NSRunningApplication] = []

    var body: some View {
        PaneHeader("General", "Where Glance works and how it goes about a task.")
        if model.vision != .passed || !model.hasRequiredAccess {
            SettingsCard {
                SettingRow("sparkles", "Finish setting up", "Start Now turns on once Glance has access and a checked model.") {
                    Button("Continue Setup") { show(model.hasRequiredAccess ? .model : .permissions) }
                        .buttonStyle(PillButtonStyle(kind: .primary))
                }
            }
        }
        if model.vision == .passed {
            SettingsCard {
                controlTarget
                if model.selectedApplication == nil {
                    Divider()
                    SettingSwitch("filemenu.and.cursorarrow", "Use Mac pointer for menus", "Lines up desktop menus with where you are.", isOn: $alignMenuPointer)
                }
                if model.hasLive, model.selectedApplication != nil { appPreview }
                Divider()
                SettingSwitch("cursorarrow.motionlines", "Pointer animation", "Shows Glance’s own pointer while it works. Clicks go to the same place either way.",
                              isOn: Binding(get: { !hideCursorDuringLiveSession }, set: { hideCursorDuringLiveSession = !$0 }))
                if model.selectedApplication == nil {
                    Divider()
                    SettingSwitch("cursorarrow.rays", "Follow my pointer between tasks", "Keeps Glance’s pointer beside yours while it waits.",
                                  isOn: $followMacPointer)
                        .disabled(hideCursorDuringLiveSession)
                }
            }
        }
        if model.draft.offersLiveMode {
            SettingsCard {
                SettingSwitch("waveform.path.ecg", "Live Mode", model.hasLive ? "End Execute to change modes. Voice stays on this Mac." :
                                liveMode ? "Watches for screen changes on this Mac. Selected screenshots and text go to \(model.draft.service)." :
                                "Uses standard screen timing. Voice stays on this Mac.", isOn: $liveMode)
                    .disabled(model.hasLive || model.starting)
                if liveMode { PerformanceSummary() }
                if model.draft.provider == .openAI, model.draft.plan {
                    Divider()
                    SettingSwitch("brain", "Adaptive reasoning", "Simple actions use your selected effort. Complex tasks can use extra ChatGPT requests for planning and review.",
                                  isOn: $adaptiveReasoning)
                        .disabled(model.hasLive || model.starting)
                }
            }
        }
    }

    private var appPreview: some View {
        DisclosureGroup("App preview") {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                if let data = model.appPreview, let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable().scaledToFit()
                        .frame(maxHeight: 230)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Read-only view of the selected app")
                } else {
                    Text("Waiting for the app window…").font(Theme.caption)
                }
            }
            .padding(.top, Theme.small)
        }
        .font(Theme.label)
    }

    private var controlTarget: some View {
        let workspace = NSWorkspace.shared.notificationCenter
        let selected = model.selectedApplication
        let name = selected.map { $0.localizedName ?? "Unavailable app" } ?? "Full Desktop"
        return SettingRow("macwindow", "Work in", selected == nil
                          ? "Choose one app to keep using your mouse and keyboard elsewhere."
                          : "Moves this app’s windows to a temporary display until End Session.") {
            Menu {
                Button { model.selectApplication(nil) } label: {
                    if selected == nil { Label("Full Desktop", systemImage: "checkmark") }
                    else { Text("Full Desktop") }
                }
                Section("Independent control") {
                    ForEach(apps, id: \.processIdentifier) { app in
                        let title = app.localizedName ?? "Unavailable app"
                        let duplicate = apps.filter { $0.localizedName == title }.count > 1
                        let label = duplicate ? "\(title) (\(app.processIdentifier))" : title
                        Button { model.selectApplication(app) } label: {
                            if selected == app { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                    }
                    if apps.isEmpty { Text("Open an app to choose it here") }
                }
            } label: { Text(name).lineLimit(1).truncationMode(.middle) }
            .frame(width: 156)
            .accessibilityLabel("Work in \(name)")
            .disabled(model.hasLive || model.starting)
            .onAppear { apps = model.applications }
            .onReceive(workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)
                .merge(with: workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification),
                       workspace.publisher(for: NSWorkspace.didHideApplicationNotification),
                       workspace.publisher(for: NSWorkspace.didUnhideApplicationNotification))) { _ in
                apps = model.applications
            }
        }
    }
}

/// How the user talks to Glance.
struct VoicePane: View {
    @ObservedObject var model: AppModel
    @StateObject private var keys = HeldKeys()
    @State var choosing = false
    @AppStorage("incrementalVoice") private var incrementalVoice = true

    var body: some View {
        PaneHeader("Voice", "Speech is turned into text on this Mac. Audio never leaves it.")
        SettingsCard {
            SettingRow("keyboard", "Talk Key", "Hold to talk. Press twice for hands-free.") {
                Button { choosing.toggle() } label: {
                    HStack(spacing: Theme.medium) {
                        Keycap(key: model.talkKey, isDown: keys.down == model.talkKey)
                        Text(choosing ? "Cancel" : "Change").font(Theme.label).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk key: \(model.talkKey.name)")
                .accessibilityHint("Opens the choice of keys.")
            }
            if choosing { choices }
            if model.draft.provider != .local {
                Divider()
                SettingSwitch("waveform", "Act while speaking", "Starts navigation early. \(model.draft.provider.company) can receive partial text and screen images.",
                              isOn: $incrementalVoice)
            }
        }
        .onChange(of: keys.down) { _, key in if choosing, let key { choose(key) } }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            Text("Press the key you want, or click it. Pick one no other app uses.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 6) {
                ForEach(TalkKey.allCases, id: \.self) { key in
                    Button { choose(key) } label: { Keycap(key: key, isDown: key == model.talkKey) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(key == model.talkKey ? .isSelected : [])
                }
            }
        }
        .padding(Theme.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.medium))
    }

    private func choose(_ key: TalkKey) {
        model.talkKey = key
        choosing = false
    }
}

/// What others can see of Glance, and how its typing and clicking behave.
struct InputPane: View {
    @ObservedObject var model: AppModel
    @AppStorage(CompatibilitySettings.screenCaptureKey) private var hideFromScreenCapture = false
    @AppStorage(CompatibilitySettings.pointerSpeedKey) private var pointerSpeed = CompatibilitySettings.defaultPointerSpeed
    @AppStorage(CompatibilitySettings.typingWPMKey) private var typingWPM = CompatibilitySettings.defaultWPM
    @AppStorage(CompatibilitySettings.inputTimingKey) private var naturalInputTiming = false

    var body: some View {
        PaneHeader("Screen capture & input", "What others can see of Glance, and how it types and clicks.")
        SettingsCard {
            SettingSwitch("eye.slash", "Hide from screen capture", "Where macOS supports it, Glance’s windows and its menu-bar icon during Execute stay out of screen shares and recordings. Some ScreenCaptureKit apps may still include them.",
                          isOn: $hideFromScreenCapture)
            Divider()
            SettingRow("square.stack.3d.up.slash", "Hide overlays", "Hides or restores everything Glance draws on screen, from any app.") {
                Text("⌃⌥⌘H").font(Theme.label).padding(.horizontal, Theme.medium).frame(height: 24)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.keyRadius))
            }
        }
        SettingsCard {
            SettingSwitch("hand.tap", "Natural input timing", "Types one character at a time without using the clipboard and holds clicks briefly. In Full Desktop, foreground clicks move the Mac pointer.",
                          isOn: $naturalInputTiming)
            if naturalInputTiming {
                Divider()
                Stepper(value: $typingWPM, in: CompatibilitySettings.typingRange, step: 5) {
                    Text("Typing speed · \(CompatibilitySettings.boundedWPM(typingWPM)) WPM")
                        .font(Theme.label).monospacedDigit()
                }
                .accessibilityHint("Adjust the target words per minute in steps of five.")
                pointerSpeedSlider
            }
        }
        .onChange(of: hideFromScreenCapture) { _, enabled in
            CapturePrivacy.setMonitoring(enabled)
            CapturePrivacy.refresh()
        }
    }

    private var pointerSpeedSlider: some View {
        let speed = CompatibilitySettings.boundedPointerSpeed(pointerSpeed)
        return HStack(spacing: Theme.medium) {
            Text("Pointer speed").font(Theme.label)
            Slider(value: Binding(get: { speed }, set: { pointerSpeed = $0 }),
                   in: CompatibilitySettings.pointerSpeedRange, step: 10)
                .controlSize(.small)
                .accessibilityLabel("Pointer speed")
                .accessibilityValue("\(Int(speed.rounded())) percent")
            Text("\(Int(speed.rounded()))%")
                .font(Theme.label).monospacedDigit()
                .frame(width: 48, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .help("Adjust travel speed before Full Desktop clicks. 100% is the default.")
    }
}

struct PerformanceSummary: View {
    @ObservedObject private var metrics = LivePerformance.shared

    private func metric(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            Spacer()
            Text(value).font(Theme.label).monospacedDigit()
        }
    }

    /// Of a provider that runs as a process on this Mac.
    @ViewBuilder private func connection(_ stats: TransportStats) -> some View {
        let ms = { (value: Double?) in value.map { "\(Int($0.rounded()))" } ?? "—" }
        Divider()
        metric("Process / handshake / session", "\(ms(stats.processMs)) / \(ms(stats.initializeMs)) / \(ms(stats.sessionMs)) ms")
        metric("Encode / send · latest turn", "\(ms(stats.encodeMs)) / \(ms(stats.dispatchMs)) ms")
        metric("Requests on an open connection", "\(stats.reused) of \(stats.requests)")
        metric("Launches / recoveries", "\(stats.launches) / \(stats.recoveries)")
        metric("Output speed · latest turn", stats.tokensPerSecond.map { String(format: "%.0f tokens/s", $0) } ?? "—")
    }

    var body: some View {
        DisclosureGroup {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                VStack(spacing: 7) {
                    metric("Command connection", metrics.status)
                    metric("First action", metrics.firstAction.map {
                        if $0 < 0 { return "\(-$0) ms before final" }
                        return $0 == 0 ? "<1 ms" : "\($0) ms"
                    } ?? "—")
                    metric("First output · latest turn", metrics.firstOutput.map { "\($0) ms" } ?? "—")
                    metric("First command · latest turn", metrics.firstCommand.map { "\($0) ms" } ?? "—")
                    metric("Between actions · median", metrics.betweenActions.map { "\($0) ms" } ?? "—")
                    metric("Screen capture and encoding", metrics.picture.map { "\($0) ms" } ?? "—")
                    metric("Task time", (metrics.started.map { Int(nowMs() - $0) } ?? metrics.duration)
                        .map { String(format: "%.1f s", Double($0) / 1000) } ?? "—")
                    metric("Model turns / voice previews", "\(metrics.requests) / \(metrics.previews)")
                    metric("Requested effort · latest turn", metrics.requestedEffort?.capitalized ?? "—")
                    metric("Planning / review turns", "\(metrics.planningTurns) / \(metrics.reviewTurns)")
                    metric("Locally resolved actions", "\(metrics.localActions)")
                    metric("Model turns avoided · estimate", "\(metrics.estimatedSavings)")
                    metric("Repeated actions held back", "\(metrics.repeats)")
                    if let stats = metrics.connectionStats { connection(stats) }
                }
                .padding(.top, 6)
            }
            Text("First action measures time from Send or the final transcript until input goes out. Estimates count one turn per local navigation sequence or confirmed condition followed by input.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        } label: {
            Text("Live Performance").font(Theme.label)
        }
    }
}

/// The key of the talk keys that is down while Glance has the keyboard, so setup can show that the key arrives.
/// Sees nothing typed into other apps, and needs no permission.
@MainActor private final class HeldKeys: ObservableObject {
    @Published private(set) var down: TalkKey?
    private var monitor: Any?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), code = Int64(event.keyCode)
            let key = TalkKey.allCases.first { $0.keyCode == code && $0.isDown(flags) }
            MainActor.assumeIsolated { self?.down = key }
            return event
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
