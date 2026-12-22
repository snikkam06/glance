import CoreGraphics
import Foundation

/// Visual guidance only. Follow each subject separately using the same local
/// frames as Execute. Retain a sparse, fixed template, never a capture buffer.
/// Matching the original instead of the last result prevents gradually drifting
/// onto a different row of text.
public struct MarkTracker: Sendable {
    private let geometry: LiveGeometry
    private let signature: [UInt8]
    private var patches: [Patch] = []

    public init(marks: [ScreenMark], frame: LiveFrame) {
        geometry = frame.geometry
        signature = frame.signature
        guard Self.valid(frame) else { return }
        patches = marks.prefix(5).compactMap { Patch(mark: $0, frame: frame) }
    }

    /// Lost marks stay gone, even if similar content later comes into view.
    public mutating func update(_ frame: LiveFrame) -> [ScreenMark] {
        guard frame.geometry == geometry, Self.valid(frame) else {
            patches = []
            return []
        }
        let changed = signature != frame.signature && SceneClock.differs(signature, frame.signature)
        patches = patches.compactMap { $0.located(in: frame, changed: changed) }
        return patches.map(\.mark)
    }

    private static func valid(_ frame: LiveFrame) -> Bool {
        let bounds = frame.geometry.display
        return bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite &&
            !bounds.isEmpty && !bounds.isInfinite && frame.geometry.applicationPID == nil &&
            frame.width > 1 && frame.height > 1 && frame.width <= 16384 && frame.height <= 16384 &&
            frame.geometry.pixels == CGSize(width: frame.width, height: frame.height) &&
            frame.pixels.count == frame.width * frame.height * 4
    }

    private struct Sample: Sendable {
        let index: Int
        let blue, green, red: Int

        // The scaled capture may place a one-pixel stroke between rows after
        // scrolling. A 2 × 2 average suppresses that phase change.
        init(_ pixels: [UInt8], index: Int, stride: Int) {
            self.index = index
            func average(_ i: Int) -> Int {
                (Int(pixels[i]) + Int(pixels[i + 4]) + Int(pixels[i + stride]) + Int(pixels[i + stride + 4])) / 4
            }
            blue = average(index)
            green = average(index + 1)
            red = average(index + 2)
        }

        func difference(_ pixels: [UInt8], shift: Int, stride: Int) -> Int {
            let other = Sample(pixels, index: index + shift, stride: stride)
            return max(abs(blue - other.blue), abs(green - other.green), abs(red - other.red))
        }
    }

    private struct Patch: Sendable {
        let original: ScreenMark
        var mark: ScreenMark
        let samples: [Sample]
        let contrast: Int
        let probeLimit: Int
        let rangeX, rangeY: ClosedRange<Int>
        var x = 0, y = 0

        init?(mark: ScreenMark, frame: LiveFrame) {
            let bounds = frame.geometry.display
            guard bounds.contains(mark.start), bounds.contains(mark.end), mark.via.allSatisfy(bounds.contains) else { return nil }
            original = mark
            self.mark = mark
            let center = mark.target
            let u = Int((center.x - bounds.minX) / bounds.width * CGFloat(frame.width))
            let v = Int((center.y - bounds.minY) / bounds.height * CGFloat(frame.height))
            let left = max(0, u - 24), right = min(frame.width - 2, u + 24)
            let top = max(0, v - 18), bottom = min(frame.height - 2, v + 18)
            rangeX = -left...(frame.width - 2 - right)
            rangeY = -top...(frame.height - 2 - bottom)

            var points = [Sample]()
            var b = 0, g = 0, r = 0
            // Stagger samples so a thin stroke cannot fall between grid columns.
            for row in top...bottom {
                let offset = (row - top) * 4 % 9
                for col in stride(from: left + offset, through: right, by: 9) {
                    let i = (row * frame.width + col) * 4
                    let point = Sample(frame.pixels, index: i, stride: frame.width * 4)
                    points.append(point)
                    b += point.blue
                    g += point.green
                    r += point.red
                }
            }
            b /= points.count
            g /= points.count
            r /= points.count
            func deviation(_ p: Sample) -> Int {
                max(abs(p.blue - b), abs(p.green - g), abs(p.red - r))
            }
            // Test distinctive foreground pixels first. Most candidates can be
            // ruled out with just a few reads, even on a white document.
            samples = points.sorted { deviation($0) > deviation($1) }
            contrast = samples.reduce(0) { $0 + deviation($1) }
            probeLimit = samples.prefix(3).reduce(0) { $0 + deviation($1) } * 3 / 4
        }

        func located(in frame: LiveFrame, changed: Bool) -> Patch? {
            let pixels = frame.pixels
            let shift = (y * frame.width + x) * 4
            let error = samples.reduce(0) { $0 + $1.difference(pixels, shift: shift, stride: frame.width * 4) }
            // A featureless patch gives no evidence of motion.
            if contrast < 5 * samples.count { return !changed && error <= 3 * samples.count ? self : nil }
            if error <= contrast / 10 { return self }

            // Long one-axis scrolls and shorter pans between successive frames.
            // The search is bounded regardless of display size.
            let limit = min(20 * samples.count, contrast * 2 / 5)
            var matches: [(x: Int, y: Int, error: Int)] = []
            for dy in max(y - 160, rangeY.lowerBound)...min(y + 160, rangeY.upperBound) {
                let radius = dy == y ? 160 : abs(dy - y) <= 24 ? 24 : 0
                candidate: for dx in max(x - radius, rangeX.lowerBound)...min(x + radius, rangeX.upperBound) {
                    let delta = (dy * frame.width + dx) * 4
                    var score = 0
                    for i in samples.indices {
                        score += samples[i].difference(pixels, shift: delta, stride: frame.width * 4)
                        if score > limit || (i == 2 && score > probeLimit) { continue candidate }
                    }
                    matches.append((dx, dy, score))
                }
            }
            // Neighboring pixels can all fit an antialiased edge. A second
            // plausible location farther away is ambiguous (e.g. repeated rows).
            guard let best = matches.min(by: { $0.error < $1.error }),
                  !matches.contains(where: {
                      $0.error <= best.error + limit / 8 && (abs($0.x - best.x) > 2 || abs($0.y - best.y) > 2)
                  }) else { return nil }
            let bounds = frame.geometry.display
            func moved(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x + CGFloat(best.x) * bounds.width / CGFloat(frame.width),
                        y: p.y + CGFloat(best.y) * bounds.height / CGFloat(frame.height))
            }
            let start = moved(original.start), end = moved(original.end), via = original.via.map(moved)
            guard bounds.contains(start), bounds.contains(end), via.allSatisfy(bounds.contains) else { return nil }
            var result = self
            result.x = best.x
            result.y = best.y
            result.mark = ScreenMark(kind: original.kind, start: start, end: end, label: original.label, via: via)
            return result
        }
    }
}
