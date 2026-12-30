import SwiftUI

/// Settings lit by Visi: two soft glows in the colors of the face, and the wave lines across the top. Everything here
/// is decoration, so it takes no clicks and says nothing to VoiceOver.
struct VisiAurora: View {
    @Environment(\.visiPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var plain

    var body: some View {
        ZStack(alignment: .top) {
            Theme.background
            if !plain {
                let strength = scheme == .dark ? 1.0 : 0.55
                RadialGradient(colors: [palette.first.opacity(0.42 * strength), .clear],
                               center: UnitPoint(x: 0.08, y: 0.1), startRadius: 0, endRadius: 360)
                RadialGradient(colors: [palette.last.opacity(0.2 * strength), .clear],
                               center: UnitPoint(x: 1, y: 0), startRadius: 0, endRadius: 420)
                RadialGradient(colors: [palette.first.opacity(0.16 * strength), .clear],
                               center: UnitPoint(x: 0.72, y: 1.05), startRadius: 0, endRadius: 340)
                WaveBackdrop().frame(height: 120).opacity(0.8)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The light around Visi, which slowly breathes unless motion is reduced.
struct VisiHalo: View {
    @Environment(\.visiPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [palette.last.opacity(0.5), palette.first.opacity(0.18), .clear],
                                         center: .center, startRadius: 18, endRadius: 72))
                .scaleEffect(out ? 1.1 : 0.94)
            Circle().strokeBorder(palette.wash, lineWidth: 1).frame(width: 112, height: 112).opacity(out ? 0.18 : 0.42)
        }
        .frame(width: 144, height: 144)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 2.8).repeatForever(autoreverses: true)) { out = true }
        }
    }
}

/// A pane of glass: the aurora shows through, and its top edge catches Visi's colors.
struct Glass: ViewModifier {
    var radius: CGFloat = Theme.panelRadius
    @Environment(\.visiPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(Theme.surface.opacity(scheme == .dark ? 0.66 : 0.8), in: shape)
            .overlay(shape.strokeBorder(LinearGradient(colors: [palette.last.opacity(0.55), Theme.border.opacity(0.7), palette.first.opacity(0.3)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)))
            .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.07), radius: 14, y: 6)
    }
}

/// A setting's symbol on a small tile of Visi's colors.
struct SymbolTile: View {
    let symbol: String
    @Environment(\.visiPalette) private var palette

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(palette.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: palette.first.opacity(0.45), radius: 5, y: 2)
            .accessibilityHidden(true)
    }
}
