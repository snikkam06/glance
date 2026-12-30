import MacDesktop
import LiveBrain
import Providers
import SkySteerCore
import SwiftUI

/// The pages of Settings, in the order a new user needs them.
enum SettingsPane: CaseIterable, Identifiable {
    case permissions, model, general, voice, input

    var id: Self { self }

    var title: String {
        switch self {
        case .permissions: return "Permissions"
        case .model: return "Model"
        case .general: return "General"
        case .voice: return "Voice"
        case .input: return "Screen & Input"
        }
    }

    var symbol: String {
        switch self {
        case .permissions: return "lock.shield"
        case .model: return "cpu"
        case .general: return "gearshape"
        case .voice: return "mic"
        case .input: return "cursorarrow.rays"
        }
    }
}

/// First screen and Settings in one: a sidebar of topics, one page at a time, and Start Now always in view. Until setup
/// is done it opens on what is missing. Nothing is requested until the user chooses it.
struct ConnectView: View {
    static let size = CGSize(width: 720, height: 640)

    @StateObject private var colors = VisiColors()
    @ObservedObject var model: AppModel
    let start: () -> Void
    /// The page the user picked. Without one the window follows setup.
    @State var chosen: SettingsPane?
    @State private var preview: VisiState.Preview?
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pane: SettingsPane {
        if let chosen { return chosen }
        // Unknown for a moment after launch, which is no reason to show Permissions to everyone who is done.
        if !model.permissions.isEmpty && !model.hasRequiredAccess { return .permissions }
        return model.vision == .passed ? .general : .model
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.wide) { page }
                        .padding(.horizontal, Theme.edge)
                        .padding(.top, 34)
                        .padding(.bottom, Theme.edge)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                // A new page starts at its top.
                .id(pane)
            }
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(VisiAurora())
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.12), value: pane)
        .modifier(VisiTheme(colors: colors))
        .foregroundStyle(Theme.text)
        .onChange(of: model.hasRequiredAccess) { chosen = nil }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    @ViewBuilder private var page: some View {
        switch pane {
        case .permissions: PermissionsPane(model: model)
        case .model: ModelPane(model: model)
        case .general: GeneralPane(model: model, show: { chosen = $0 })
        case .voice: VoicePane(model: model)
        case .input: InputPane(model: model)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: Theme.small) {
            ZStack {
                VisiHalo()
                VisiAvatar(activity: model.vision == .checking || model.starting ? .thinking : .resting,
                           size: 96, preview: preview)
                    .contentShape(Rectangle())
                    .contextMenu { VisiPreviewMenu(preview: $preview) }
                    .help("Right-click to preview Visi expressions and gestures")
                    .accessibilityLabel("Preview Visi")
                    .expireVisiPreview($preview)
            }
            .frame(height: 128)
            Text("Glance").font(.system(size: 26, weight: .bold, design: .rounded)).tracking(-0.4)
                .accessibilityAddTraits(.isHeader)
            Text(setupStatus).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 28, alignment: .top)
                .padding(.bottom, Theme.wide)
            ForEach(SettingsPane.allCases) { item in
                SidebarItem(pane: item, selected: item == pane, mark: mark(item), selection: selection) { chosen = item }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.large)
        .padding(.top, 22)
        .frame(width: 204)
    }

    private func mark(_ pane: SettingsPane) -> SidebarItem.Mark? {
        switch pane {
        case .permissions:
            if model.permissions.isEmpty { return nil }
            return model.hasRequiredAccess ? .done : .needed
        case .model: return model.vision == .passed ? (model.speedMismatch ? .needed : .done) : .needed
        case .general, .voice, .input: return nil
        }
    }

    private var setupStatus: String {
        if model.hasLive, let app = model.selectedApplication {
            return "Working in \(app.localizedName ?? "the selected app"). Press Esc to pause."
        }
        if model.hasLive { return "Execute is on. Press Esc to pause." }
        if model.starting { return "Starting Execute…" }
        if !model.hasRequiredAccess { return "Choose what the app can access." }
        if model.vision == .checking { return "Checking your model…" }
        if model.vision != .passed { return model.draft.connected ? "Check your model to finish setup." : "Connect a model to control your Mac." }
        return model.supportsVoice ? "Ready for spoken and typed tasks." : "Ready for typed tasks."
    }

    // MARK: Start

    /// What the user agrees to stands right beside the button that starts it, on every page and in every state of setup.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            if let app = model.selectedApplication, !model.hasLive, model.vision == .passed {
                Label("Move \(app.localizedName ?? "the selected app") to a temporary display until End Session.",
                      systemImage: "rectangle.on.rectangle")
                    .font(Theme.label).fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle.fill").font(Theme.body).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 24) {
                Text(footerDisclosure)
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if model.hasLive {
                        Button("End Session", action: model.endSession).buttonStyle(PillButtonStyle(wide: true))
                    } else {
                        // Never the default button: Return alone must not start real input.
                        Button(model.starting ? "Starting…" : "Start Now", action: start)
                            .buttonStyle(PillButtonStyle(kind: .primary, wide: true))
                            .disabled(!model.canStart)
                            .shadow(color: model.canStart ? colors.palette.first.opacity(0.75) : .clear, radius: 14)
                    }
                }
                .frame(width: 168)
            }
        }
        .padding(.horizontal, Theme.edge)
        .padding(.vertical, Theme.wide)
        .modifier(Glass())
        .padding([.horizontal, .bottom], Theme.large)
    }

    private var footerDisclosure: LocalizedStringKey {
        let images = model.selectedApplication == nil ? "Screen images" : "Images of the selected app"
        switch model.draft.provider {
        case .openAI:
            if model.draft.plan {
                return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. Audio stays on this Mac. \(images) and text go to OpenAI using your ChatGPT plan."
            }
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. \(images) and text go to \(ProviderDraft.host), billed to your key."
        case .antigravity:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Audio stays on this Mac. \(images) and text go to Google and may be saved in Antigravity history."
        case .claude:
            if model.draft.claudeKeyed {
                return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Audio stays on this Mac. \(images) and text go to \(model.draft.destinationAddress), billed to your key."
            }
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses. Audio stays on this Mac. \(images) and text go to Anthropic through Claude Code, using your Claude plan."
        case .local:
            return "It clicks and types without asking, and can send, delete or buy. **Esc** pauses the task. \(images) and text go directly to http://\(model.draft.destinationAddress) on this Mac."
        }
    }
}

private struct SidebarItem: View {
    enum Mark { case done, needed }

    let pane: SettingsPane
    let selected: Bool
    let mark: Mark?
    let selection: Namespace.ID
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.visiPalette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            HStack(spacing: Theme.medium) {
                Image(systemName: pane.symbol).frame(width: 18)
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(Theme.textMuted))
                    .accessibilityHidden(true)
                Text(pane.title).font(.system(size: 13, weight: selected ? .semibold : .regular, design: .rounded))
                Spacer(minLength: 0)
                switch mark {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                case .needed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.warning)
                case nil: EmptyView()
                }
            }
            .foregroundStyle(selected ? Theme.text : Theme.textSecondary)
            .padding(.horizontal, Theme.large)
            .frame(height: 36)
            .background {
                // One highlight, which slides to the page that was picked.
                if selected {
                    shape.fill(LinearGradient(colors: [palette.first.opacity(0.42), palette.last.opacity(0.14)],
                                              startPoint: .leading, endPoint: .trailing))
                        .overlay(shape.strokeBorder(palette.last.opacity(0.45)))
                        .matchedGeometryEffect(id: "page", in: selection)
                } else if hovering {
                    shape.fill(Theme.fill.opacity(0.5))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityValue(mark == .done ? "Done" : mark == .needed ? "Needs attention" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: Shared pieces

/// The title of a page, with one sentence on what it is for.
struct PaneHeader: View {
    let title: String
    let text: String

    init(_ title: String, _ text: String) {
        self.title = title
        self.text = text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.small) {
            Text(title).font(.system(size: 24, weight: .bold, design: .rounded)).tracking(-0.3).accessibilityAddTraits(.isHeader)
            Text(text).font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One group of related rows.
struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.large) { content }
            .padding(Theme.wide)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(Glass())
    }
}

/// A setting's symbol, name and what it does on the left, its control on the right.
struct SettingRow<Control: View>: View {
    let symbol: String
    let title: String
    let text: String?
    @ViewBuilder let control: Control

    init(_ symbol: String, _ title: String, _ text: String? = nil, @ViewBuilder control: () -> Control) {
        self.symbol = symbol
        self.title = title
        self.text = text
        self.control = control()
    }

    var body: some View {
        HStack(spacing: Theme.large) {
            SymbolTile(symbol: symbol)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.heading)
                if let text {
                    Text(text).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control
        }
    }
}

struct SettingSwitch: View {
    let symbol: String
    let title: String
    let text: String
    @Binding var isOn: Bool

    init(_ symbol: String, _ title: String, _ text: String, isOn: Binding<Bool>) {
        self.symbol = symbol
        self.title = title
        self.text = text
        _isOn = isOn
    }

    var body: some View {
        SettingRow(symbol, title, text) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

// MARK: Permissions

struct PermissionsPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        PaneHeader("Allow Mac Access", "Glance needs these to see your screen and act for you. macOS asks once for each.")
        SettingsCard {
            ForEach(Permission.allCases) { permission in
                if permission != Permission.allCases.first { Divider() }
                PermissionRow(permission: permission,
                              isNext: permission == Permission.required.first { model.permissions[$0] != true },
                              granted: model.permissions[permission], refused: model.wasRefused(permission),
                              ask: { Task { await model.check(permission, request: true) } },
                              open: { model.openSettings(for: permission) })
            }
        }
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    /// The one to allow now.
    var isNext = false
    let granted: Bool?
    let refused: Bool
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(spacing: Theme.medium) {
            Image(systemName: permission.symbol).foregroundStyle(Theme.textSecondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(Theme.label)
                if granted != true {
                    Text(refused ? "Already on in System Settings? Quit and reopen Glance." : permission.purpose)
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer(minLength: 0)
            if granted == true {
                Image(systemName: "checkmark").font(Theme.label).foregroundStyle(Theme.success).accessibilityHidden(true)
            } else {
                Button(refused ? "Open Settings" : "Allow", action: refused ? open : ask)
                    .buttonStyle(PillButtonStyle(kind: isNext ? .primary : .secondary))
                    .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
            }
        }
    }
}

struct FieldFrame: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .font(Theme.body)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.medium))
            .overlay(RoundedRectangle(cornerRadius: Theme.medium).strokeBorder(isFocused ? Theme.accent : Theme.border))
    }
}
