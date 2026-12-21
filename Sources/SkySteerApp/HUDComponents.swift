import AppKit
import SwiftUI

/// Adaptive frosted-glass palette shared by the floating pill and lower status bubble.
enum HUDGlassStyle {
    static func toneColor(_ tone: HUDTone) -> Color {
        switch tone {
        case .accent: return .white
        case .warning: return Color(nsColor: .systemOrange)
        case .success: return Color(nsColor: .systemGreen)
        case .danger: return Color(nsColor: .systemRed)
        case .neutral: return .white.opacity(0.8)
        }
    }
}

extension View {
    /// Applies the adaptive frosted glass surface, specular hairline, and soft outer shadow in any shape.
    func hudGlass<S: InsettableShape>(in shape: S) -> some View {
        modifier(HUDGlassModifier(shape: shape))
    }
}

private struct HUDGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme
    @Environment(\.visiPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var solid

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let base = dark ? Color(white: 0.055) : Color.white
        content
            .background(palette.wash.opacity(dark ? 0.29 : 0.12), in: shape)
            .background(base.opacity(solid ? 1 : 0.93), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(palette.selected.opacity(dark ? 0.62 : 0.75), lineWidth: 0.85))
            .shadow(color: palette.first.opacity(dark ? 0.18 : 0.12), radius: 7, y: 1)
            .shadow(color: .black.opacity(0.21), radius: 4, y: 2)
    }
}

/// Hover and pointing-hand tracking for controls inside a non-activating panel where SwiftUI `.onHover` is unreliable.
struct HUDHoverCursorArea: NSViewRepresentable {
    var pointingHand: Bool = true
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.pointingHand = pointingHand
        view.onHover = onHover
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.pointingHand = pointingHand
        view.onHover = onHover
    }

    final class TrackingView: NSView {
        var pointingHand = true
        var onHover: ((Bool) -> Void)?
        private var hovering = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                    owner: self
                )
            )
        }

        override func mouseEntered(with event: NSEvent) {
            hovering = true
            if pointingHand { NSCursor.pointingHand.set() }
            onHover?(true)
        }

        override func mouseMoved(with event: NSEvent) {
            if hovering, pointingHand { NSCursor.pointingHand.set() }
        }

        override func mouseExited(with event: NSEvent) {
            guard hovering else { return }
            hovering = false
            if pointingHand { NSCursor.arrow.set() }
            onHover?(false)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil, hovering {
                hovering = false
                if pointingHand { NSCursor.arrow.set() }
                onHover?(false)
            }
        }
    }
}

/// An active control picks up the same two colors as Visi's face.
struct HUDCircleButton<Icon: View>: View {
    let label: String
    var hint: String? = nil
    var selected = false
    var isDisabled = false
    var onHover: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @Environment(\.visiPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon()
                .foregroundStyle(selected ? Color(white: 0.08) : .white)
                .frame(width: 32, height: 32)
                .background {
                    if selected {
                        Circle().fill(palette.selected)
                            .shadow(color: palette.last.opacity(0.4), radius: 4)
                    }
                    Circle().fill(.white.opacity(hovering ? 0.16 : 0))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.40 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
        .overlay {
            if !isDisabled {
                HUDHoverCursorArea { inside in
                    hovering = inside
                    onHover(inside)
                }
            }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
    }
}

struct VisiMicBadge: View {
    @Environment(\.visiPalette) private var palette

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.black)
            .frame(width: 21, height: 21)
            .background(palette.selected, in: Circle())
            .overlay(Circle().strokeBorder(.black.opacity(0.32), lineWidth: 1))
            .shadow(color: .black.opacity(0.27), radius: 2, y: 1)
            .accessibilityLabel("Hands-free microphone on")
    }
}

struct VisiSendIcon: View {
    @Environment(\.visiPalette) private var palette

    var body: some View {
        Image(systemName: "arrow.up")
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.black)
            .frame(width: 30, height: 30)
            .background(palette.selected, in: Circle())
    }
}
