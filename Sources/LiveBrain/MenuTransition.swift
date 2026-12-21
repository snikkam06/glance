import Foundation

/// One menu level. Only a fresh observation can inform the next step. A changed
/// region is a reading aid, never proof of a selection or authority to click.
struct MenuTransition {
    let pixel: CGPoint
    let hover: Bool
    let input: Double
    let geometry: LiveGeometry
    let signature: [UInt8]

    init?(step: Step, native: Bool, live: Bool, holding: Bool, before: LiveFrame, input: Double) {
        guard !holding, live || step.name == "menu" else { return nil }
        switch step.command {
        case .move(let x, let y):
            pixel = CGPoint(x: x, y: y)
            hover = true
        case .click(let x, let y, let kind):
            guard step.name == "menu" || native || kind == .right else { return nil }
            pixel = CGPoint(x: x, y: y)
            hover = false
        default: return nil
        }
        self.input = input
        geometry = before.geometry
        signature = before.signature
    }

    /// A highlighted row alone is too short. Look to either side of the
    /// pointer and above and below it (menus flip near display edges).
    func expandedRegion(in frame: LiveFrame) -> CGRect? {
        let columns = Signature.columns, rows = Signature.rows
        guard frame.geometry == geometry, frame.capturedAt > input,
              signature.count == columns * rows, frame.signature.count == signature.count else { return nil }
        let size = geometry.pixels
        let w = size.width / CGFloat(columns), h = size.height / CGFloat(rows)
        let neighborhood = CGRect(origin: pixel, size: .zero).insetBy(dx: -380, dy: -440)
        // Moving a highlight changes two separated rows. Do not measure the
        // empty space between them as a newly opened list.
        var bounds = CGRect.null, consecutive = 0, longest = 0
        for row in 0..<rows {
            var band = CGRect.null, count = 0
            for column in 0..<columns {
                let i = row * columns + column
                guard abs(Int(signature[i]) - Int(frame.signature[i])) > 12 else { continue }
                let cell = CGRect(x: CGFloat(column) * w, y: CGFloat(row) * h, width: w, height: h)
                guard neighborhood.intersects(cell) else { continue }
                band = band.union(cell)
                count += 1
            }
            guard count >= 2 else { consecutive = 0; continue }
            bounds = bounds.union(band)
            consecutive += 1
            longest = max(longest, consecutive)
        }
        guard longest >= 4, bounds.width >= 3 * w,
              bounds.insetBy(dx: -160, dy: -50).contains(pixel),
              bounds.width <= 640, bounds.height <= 720 else { return nil }
        return bounds.insetBy(dx: -2 * w, dy: -h).intersection(CGRect(origin: .zero, size: size))
    }

    /// Give hover timers time to fire even after the row lights up. Stop
    /// early for a settled expansion and bound the wait on animated screens.
    func observe(_ frames: LiveFrameSource, valid: @Sendable () -> Bool) async -> LiveFrame? {
        let fallback = input + (hover ? 480 : 200)
        let deadline = fallback + 180
        var previous: LiveFrame?, changedAt = input, expanded = false
        while valid(), !Task.isCancelled {
            let checked = frames.checkedAt
            guard let frame = frames.latest else { return nil }
            if frame.id != previous?.id {
                if previous.map(frame.differsMaterially(from:)) ?? true {
                    changedAt = max(input, frame.capturedAt)
                }
                previous = frame
                expanded = expandedRegion(in: frame) != nil
            }
            if checked >= changedAt + 55, expanded || checked >= fallback { return frame }
            if nowMs() >= deadline { return checked >= fallback ? frame : nil }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return nil }
        }
        return frames.latest
    }
}
