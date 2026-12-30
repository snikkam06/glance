import Foundation

/// One menu level. Only a fresh observation can inform the next step. A changed
/// region is a reading aid, never proof of a selection or authority to click.
struct MenuTransition {
    let pixel: CGPoint
    let hover: Bool
    private(set) var input: Double
    let geometry: LiveGeometry
    let signature: [UInt8]
    let pid: Int32?
    let explicit: Bool
    private let windows: [WindowStamp]
    private let pixels: [UInt8]
    private var remaining = 4

    init?(step: Step, native: Bool, live: Bool, holding: Bool, before: LiveFrame, input: Double,
          pid: Int32? = nil, windows: [WindowStamp] = [], afterMove: CGPoint? = nil) {
        guard !holding, live || step.name == "menu" else { return nil }
        switch step.command {
        case .move(let x, let y):
            pixel = CGPoint(x: x, y: y)
            hover = true
        case .key(let chord):
            // Many custom menus open at the pointer via a shortcut. If
            // this ends the batch the next picture should include that area.
            guard let afterMove, !["return", "numpadenter", "escape", "tab"].contains(chord.key) else { return nil }
            pixel = afterMove
            hover = false
        case .click(let x, let y, let kind):
            guard step.name == "menu" || native || kind == .right else { return nil }
            pixel = CGPoint(x: x, y: y)
            hover = false
        default: return nil
        }
        self.input = input
        geometry = before.geometry
        signature = before.signature
        self.pid = pid
        self.windows = windows
        explicit = native || step.name == "menu" || (step.name == "click" && !hover)
        pixels = before.pixels
    }

    /// A palette can stay open across inspection, typing and changing the
    /// highlighted row. Bound its lifetime and never follow it into another
    /// document. The executor still checks the actual click independently.
    func continuing(pid front: Int32?, windows current: [WindowStamp], geometry: LiveGeometry) -> Self? {
        guard let pid, pid == front, geometry == self.geometry, remaining > 0 else { return nil }
        func document(_ list: [WindowStamp]) -> WindowStamp? {
            list.first { !$0.isOwn && $0.pid == pid && $0.layer == 0 }
        }
        guard document(windows) == document(current) else { return nil }
        var next = self
        next.remaining -= 1
        return next
    }

    func editing(_ command: LiveCommand, at time: Double) -> Self? {
        switch command {
        case .type(let text):
            guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else { return nil }
        case .key(let chord):
            guard chord.description == "cmd+a" ||
                (chord.modifiers.isEmpty && ["up", "down", "left", "right", "delete", "forwarddelete"].contains(chord.key))
            else { return nil }
        default: return nil
        }
        var next = self
        next.input = time
        return next
    }

    /// This only requests a fresh mouse hit test from the executor. A surface
    /// above the menu must not turn its selection into an unchecked plain click.
    func covers(_ point: CGPoint?, in current: [WindowStamp]) -> Bool {
        guard let point, let pid else { return false }
        let document = windows.first { !$0.isOwn && $0.pid == pid && $0.layer == 0 }
        return WindowList.hit(at: point, in: current).stack.contains {
            !$0.isOwn && $0.pid == pid && ($0.layer > 0 || $0 == document)
        }
    }

    /// Compare actual color samples once at the end of the dwell. Dark themes
    /// and tiny labels often disappear in the 64-by-40 brightness signature.
    func colorRegion(in frame: LiveFrame) -> CGRect? {
        let width = frame.width, height = frame.height
        guard frame.geometry == geometry, frame.capturedAt > input,
              CGSize(width: width, height: height) == geometry.pixels, width > 0, height > 0,
              pixels.count == width * height * 4, frame.pixels.count == pixels.count else { return nil }
        let area = contextualRegion
        let step = 4
        var bounds = CGRect.null, consecutive = 0, longest = 0
        for y in stride(from: Int(area.minY), to: Int(area.maxY), by: step) {
            var left = width, right = 0, changes = 0
            for x in stride(from: Int(area.minX), to: Int(area.maxX), by: step) {
                let i = (y * width + x) * 4
                if abs(Int(pixels[i]) - Int(frame.pixels[i])) > 6 ||
                   abs(Int(pixels[i + 1]) - Int(frame.pixels[i + 1])) > 6 ||
                   abs(Int(pixels[i + 2]) - Int(frame.pixels[i + 2])) > 6 {
                    left = min(left, x)
                    right = x
                    changes += 1
                }
            }
            guard changes >= 4 else { consecutive = 0; continue }
            bounds = bounds.union(CGRect(x: left, y: y, width: right - left + step, height: step))
            consecutive += 1
            longest = max(longest, consecutive)
        }
        guard longest >= 9, bounds.width >= 36, bounds.insetBy(dx: -160, dy: -50).contains(pixel),
              bounds.width * bounds.height < area.width * area.height * 0.9 else { return nil }
        return bounds.insetBy(dx: -32, dy: -24).intersection(CGRect(origin: .zero, size: geometry.pixels))
    }

    func lostHoveredPopup(in current: [WindowStamp]) -> Bool {
        guard hover, let pid, let point = geometry.point(pixel.x, pixel.y),
              let popup = WindowList.front(at: point, in: windows), popup.pid == pid, popup.layer > 0 else { return false }
        return !current.contains(popup)
    }

    /// Native menus can be separate windows, including over another app.
    /// These bounds are for reading only. They never identify a click target.
    func popupRegion(in current: [WindowStamp]) -> CGRect? {
        let display = geometry.display, size = geometry.pixels
        guard let pid, display.width > 0, display.height > 0 else { return nil }
        for window in current where window.pid == pid && !window.isOwn && window.layer > 0 && !windows.contains(window) {
            let rect = window.bounds.offsetBy(dx: -display.minX, dy: -display.minY)
                .applying(CGAffineTransform(scaleX: size.width / display.width, y: size.height / display.height))
            guard rect.width >= 36, rect.height >= 32, rect.width <= 640,
                  rect.insetBy(dx: -160, dy: -60).contains(pixel) else { continue }
            return rect.insetBy(dx: -15, dy: -15).intersection(CGRect(origin: .zero, size: size))
        }
        return nil
    }

    /// Reading nearby labels is useful even when no menu appeared. Never
    /// describe this fallback to the model as evidence of a change.
    var contextualRegion: CGRect {
        CGRect(x: pixel.x - 340, y: pixel.y - 320, width: 680, height: 640)
            .intersection(CGRect(origin: .zero, size: geometry.pixels))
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

    /// A click can finish early on a settled change. During hover, closing
    /// the previous submenu looks just like opening a new one. Wait through
    /// the hover timer even when that first change fills a large rectangle.
    /// The first moment a picture can show what the step opened.
    var readyAt: Double { input + (hover ? 480 : 200) }

    func observe(_ frames: LiveFrameSource, valid: @Sendable () -> Bool) async -> LiveFrame? {
        let fallback = readyAt
        var deadline = fallback + 180
        var requested = false
        var previous: LiveFrame?, changedAt = input, canFinishEarly = false
        while valid(), !Task.isCancelled {
            let checked = frames.checkedAt
            guard let frame = frames.latest else { return nil }
            if frame.id != previous?.id {
                if previous.map(frame.differsMaterially(from:)) ?? true {
                    changedAt = max(input, frame.capturedAt)
                }
                previous = frame
                canFinishEarly = !hover && expandedRegion(in: frame) != nil
            }
            if checked >= changedAt + 55, canFinishEarly || checked >= fallback { return frame }
            if !requested, geometry.applicationPID != nil, let screen = frames as? LiveScreen,
               checked < fallback, nowMs() >= fallback {
                requested = true
                deadline = fallback + 500
                screen.requestRefresh(for: geometry)
            }
            if nowMs() >= deadline { return checked >= fallback ? frame : nil }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return nil }
        }
        return frames.latest
    }
}
