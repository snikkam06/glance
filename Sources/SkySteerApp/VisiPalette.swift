import SwiftUI

/// Two diagonal samples from Visi's canvas, with a lighter pair for selected controls.
struct VisiPalette: Equatable {
    private let rgb: [Int]
    static let calm = VisiPalette([67, 130, 218, 134, 188, 246])!

    init?(_ values: [Int]) {
        guard values.count == 6, values.allSatisfy({ (0...255).contains($0) }) else { return nil }
        rgb = values
    }

    func differs(from other: Self) -> Bool {
        zip(rgb, other.rgb).contains { abs($0 - $1) >= 5 }
    }

    private func color(_ index: Int, lift: Double = 0) -> Color {
        func channel(_ i: Int) -> Double { lift + (1 - lift) * Double(rgb[index + i]) / 255 }
        return Color(red: channel(0), green: channel(1), blue: channel(2))
    }

    var first: Color { color(0) }
    var last: Color { color(3) }
    var highlight: Color { color(3, lift: 0.44) }
    var wash: LinearGradient {
        LinearGradient(colors: [first, last], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var selected: LinearGradient {
        LinearGradient(colors: [color(0, lift: 0.5), color(3, lift: 0.36)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

@MainActor final class VisiColors: ObservableObject {
    @Published private(set) var palette = VisiPalette.calm

    func accept(_ rgb: [Int]) {
        guard let next = VisiPalette(rgb), next.differs(from: palette) else { return }
        palette = next
    }
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = VisiPalette.calm }
private struct SourceKey: EnvironmentKey { static let defaultValue: VisiColors? = nil }

extension EnvironmentValues {
    var visiPalette: VisiPalette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
    var visiColors: VisiColors? {
        get { self[SourceKey.self] }
        set { self[SourceKey.self] = newValue }
    }
}

struct VisiTheme: ViewModifier {
    @ObservedObject var colors: VisiColors
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .tint(scheme == .dark ? colors.palette.highlight : colors.palette.first)
            .environment(\.visiColors, colors)
            .environment(\.visiPalette, colors.palette)
            .animation(reduceMotion ? nil : .linear(duration: 0.16), value: colors.palette)
    }
}
