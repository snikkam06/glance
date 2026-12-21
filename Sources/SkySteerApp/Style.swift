import AppKit
import SkySteerCore
import SwiftUI

/// The colors, spaces and corners every Glance view shares, each with its light and dark value.
enum Theme {
    static let background = color(0xF9FAFC, 0x0D1017)
    static let surface = color(0xFFFFFF, 0x141923)
    static let border = color(0xDFE4EC, 0x2B3341)
    static let fill = color(0xEAEFF5, 0x212836)
    static let text = color(0x131B29, 0xFFFFFF)
    static let textSecondary = color(0x475467, 0xB3BDCF)
    static let textMuted = color(0x636F80, 0x9DA9BA)
    static let accent = color(0x005CCA, 0x79CFFF)
    static let success = color(0x2F7A5C, 0x6FB592)
    static let warning = color(0xA84B08, 0xFF8649)
    static let error = color(0xB85040, 0xE07560)
    static let errorSurface = color(0xFBEDE9, 0x2E1812)
    static let errorHover = color(0xF9D5D4, 0x462827)

    static let primary = color(0x121D31, 0xFFFFFF)
    static let primaryHover = color(0x3C3C3C, 0xD4D4D4)
    static let onPrimary = color(0xFFFFFF, 0x121D31)
    static let secondary = color(0xE9EEF5, 0x212836)
    static let secondaryHover = color(0xE7E7E7, 0x333E52)

    static let small: CGFloat = 4, medium: CGFloat = 8, large: CGFloat = 12, wide: CGFloat = 16, edge: CGFloat = 20
    static let keyRadius: CGFloat = 6, cardRadius: CGFloat = 12, panelRadius: CGFloat = 16

    static let title = Font.system(size: 24, weight: .semibold, design: .rounded)
    static let heading = Font.system(size: 14, weight: .semibold, design: .rounded)
    static let body = Font.system(size: 12)
    static let label = Font.system(size: 12, weight: .medium)
    static let caption = Font.system(size: 11)

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        func solid(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let (light, dark) = (solid(light), solid(dark))
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
}

/// The one button shape. It is drawn here because the capsule rarely has the keyboard, and macOS grays its own
/// prominent buttons in such a window.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }

    var kind = Kind.secondary
    /// For the one button that fills its card.
    var wide = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, kind: kind, wide: wide) }

    private struct Face: View {
        let configuration: Configuration
        let kind: Kind
        let wide: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.visiPalette) private var palette
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovering = false

        var body: some View {
            let lit = isEnabled && (hovering || configuration.isPressed)
            configuration.label
                .font(wide ? Theme.heading : Theme.label)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Theme.large)
                .frame(minWidth: 28, maxWidth: wide ? .infinity : nil, minHeight: wide ? 38 : 26)
                .foregroundStyle(foreground)
                .background {
                    if kind == .primary {
                        Capsule().fill(palette.selected)
                        Capsule().fill(.white.opacity(lit ? 0.18 : 0))
                    } else {
                        Capsule().fill(lit ? hover : rest)
                    }
                }
                .overlay(Capsule().strokeBorder(Theme.text.opacity(contrast == .increased ? 0.6 : 0)))
                .contentShape(Capsule())
                .contentShape(.focusEffect, Capsule())
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary: return Color(white: 0.08)
            case .secondary: return Theme.text
            case .destructive: return Theme.error
            }
        }

        private var rest: Color {
            switch kind {
            case .primary: return Theme.primary
            case .secondary: return Theme.secondary
            case .destructive: return Theme.errorSurface
            }
        }

        private var hover: Color {
            switch kind {
            case .primary: return Theme.primaryHover
            case .secondary: return Theme.secondaryHover
            case .destructive: return Theme.errorHover
            }
        }
    }
}

/// A round button with only a symbol. Its label and help say what it does.
struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Theme.text : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(hovering ? Theme.secondaryHover : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A key as it looks on the keyboard.
struct Keycap: View {
    let key: TalkKey
    /// Held right now.
    var isDown = false

    var body: some View {
        Text(key.keycap)
            .font(.system(size: 11, weight: .medium))
            .fixedSize()
            .foregroundStyle(isDown ? Color.white : Theme.text)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(isDown ? Theme.accent : Theme.fill, in: RoundedRectangle(cornerRadius: Theme.keyRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.keyRadius).strokeBorder(isDown ? .clear : Theme.border))
            .accessibilityLabel(key.name)
    }
}

extension TalkKey {
    var keycap: String {
        switch self {
        case .rightCommand: return "right ⌘"
        case .rightOption: return "right ⌥"
        case .rightControl: return "right ⌃"
        case .rightShift: return "right ⇧"
        case .leftOption: return "left ⌥"
        case .leftControl: return "left ⌃"
        }
    }
}

/// Window headers follow the local face, including expression previews.
struct WaveBackdrop: View {
    @Environment(\.visiPalette) private var palette
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            for i in 0...20 {
                let f = CGFloat(i) / 20
                var line = Path()
                line.move(to: CGPoint(x: 0.46 * w, y: h * (0.12 + f * 0.9)))
                line.addCurve(to: CGPoint(x: w, y: h * (0.06 + 0.86 * f)),
                              control1: CGPoint(x: 0.68 * w, y: h * (1.6 - f * 1.1)),
                              control2: CGPoint(x: 0.79 * w, y: h * (-0.7 + f * 1.4)))
                context.stroke(line, with: .linearGradient(Gradient(colors: [.clear, palette.first.opacity(0.4), palette.last.opacity(0.35)]),
                                                           startPoint: CGPoint(x: w * 0.54, y: 0), endPoint: CGPoint(x: w, y: 0)),
                               lineWidth: 0.65)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
