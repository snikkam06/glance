import Foundation
import LiveBrain

/// Stage only the small tracking templates. The HUD must accept the corresponding
/// terminal answer before any of them can become visible.
@MainActor final class AnswerGuidance {
    private struct Pending {
        let run: Int
        let tracker: MarkTracker
        weak var frames: LiveFrameSource?
    }

    private var pending: Pending?
    private var tracking: Task<Void, Never>?
    private var activeRun: Int?
    private let secureInput: @Sendable () -> Bool
    private let render: ([ScreenMark], Bool) -> Void

    init(secureInput: @escaping @Sendable () -> Bool = { false }, render: @escaping ([ScreenMark], Bool) -> Void) {
        self.secureInput = secureInput
        self.render = render
    }

    deinit { tracking?.cancel() }

    func prepare(_ marks: [ScreenMark], run: Int, frame: LiveFrame, frames: LiveFrameSource) {
        pending = Pending(run: run, tracker: MarkTracker(marks: marks, frame: frame), frames: frames)
    }

    func open(run: Int) {
        guard activeRun != run else { return }
        dismiss()
        guard let pending, pending.run == run, let frames = pending.frames else { return }
        self.pending = nil
        activeRun = run
        tracking = Task.detached(priority: .userInitiated) { [weak self, weak frames, secureInput] in
            var tracker = pending.tracker
            var previous: [ScreenMark] = []
            var lastID: Int?
            while !Task.isCancelled {
                guard !secureInput(), let frames, nowMs() - frames.checkedAt < 1000, let frame = frames.latest else { break }
                if frame.id != lastID {
                    lastID = frame.id
                    let marks = tracker.update(frame)
                    guard !marks.isEmpty else { break }
                    if marks != previous {
                        await self?.publish(marks, run: run, first: previous.isEmpty)
                        previous = marks
                    }
                }
                try? await Task.sleep(for: .milliseconds(66))
            }
            await self?.publish([], run: run, first: false)
        }
    }

    private func publish(_ marks: [ScreenMark], run: Int, first: Bool) {
        guard activeRun == run, !Task.isCancelled else { return }
        render(marks, first)
    }

    func dismiss() {
        tracking?.cancel()
        tracking = nil
        if activeRun != nil { render([], false) }
        activeRun = nil
    }

    func reset() {
        pending = nil
        dismiss()
    }
}
