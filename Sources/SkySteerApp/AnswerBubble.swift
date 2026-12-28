import AppKit
import Combine
import LiveBrain
import SkySteerCore
import SwiftUI

/// Where the answer bubble goes. AppKit coordinates: origin at the bottom left, y grows upward.
enum BubbleLayout {
    static let width: CGFloat = 440
    static let maxTextHeight: CGFloat = 360
    static let figureHeight: CGFloat = 232
    /// Space between the point and the card, and between the card and the screen's edge.
    static let gap: CGFloat = 14, margin: CGFloat = 8
    /// Transparent room around the card in its window, for the shadow and the close button over the corner.
    static let insets = NSEdgeInsets(top: 28, left: 28, bottom: 40, right: 28)

    struct Placement: Equatable {
        /// The card itself.
        var card: CGRect
        /// The window: the card with room for its shadow and close button.
        var frame: CGRect { CGRect(x: card.minX - insets.left, y: card.minY - insets.bottom,
                                   width: card.width + insets.left + insets.right, height: card.height + insets.top + insets.bottom) }
    }

    /// Beside the point, on the first side where the whole card fits: right, left, below, above.
    /// Where none does, it stays on screen as close to the point as it can.
    static func place(_ card: CGSize, near point: CGPoint, in visible: CGRect) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
        let midY = clamp(point.y - card.height / 2, area.minY, area.maxY - card.height)
        let midX = clamp(point.x - card.width / 2, area.minX, area.maxX - card.width)
        let candidates = [
            CGRect(x: point.x + gap, y: midY, width: card.width, height: card.height),
            CGRect(x: point.x - gap - card.width, y: midY, width: card.width, height: card.height),
            CGRect(x: midX, y: point.y - gap - card.height, width: card.width, height: card.height),
            CGRect(x: midX, y: point.y + gap, width: card.width, height: card.height),
        ]
        let rect = candidates.first { area.contains($0) } ?? CGRect(x: midX, y: midY, width: card.width, height: card.height)
        return Placement(card: rect)
    }

    /// Leave the card still on scroll until a target would pass underneath it.
    /// When space is tight, minimize the area hidden by the card.
    static func avoiding(_ obstacles: [CGRect], current: CGRect, in visible: CGRect) -> Placement {
        guard let first = obstacles.first, obstacles.contains(where: { current.intersects($0) }) else {
            return Placement(card: current)
        }
        let area = visible.insetBy(dx: margin, dy: margin)
        let w = current.width, h = current.height
        let x = min(max(first.midX - w / 2, area.minX), area.maxX - w)
        let y = min(max(first.midY - h / 2, area.minY), area.maxY - h)
        let candidates = [
            CGPoint(x: first.maxX + gap, y: y), CGPoint(x: first.minX - gap - w, y: y),
            CGPoint(x: x, y: first.minY - gap - h), CGPoint(x: x, y: first.maxY + gap),
            CGPoint(x: area.minX, y: area.maxY - h), CGPoint(x: area.maxX - w, y: area.maxY - h),
            CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX - w, y: area.minY)
        ].map { CGRect(origin: $0, size: current.size) }.filter { area.contains($0) }
        func overlap(_ card: CGRect) -> CGFloat {
            obstacles.reduce(0) { total, rect in
                let part = card.intersection(rect)
                return total + part.width * part.height
            }
        }
        return Placement(card: ([current] + candidates).min { overlap($0) < overlap($1) } ?? current)
    }

    /// Under the capsule, for an answer about nothing on the screen.
    static func place(_ card: CGSize, below capsule: CGRect, in visible: CGRect) -> Placement {
        let area = visible.insetBy(dx: margin, dy: margin)
        let x = min(max(capsule.midX - card.width / 2, area.minX), max(area.minX, area.maxX - card.width))
        var y = capsule.minY - gap - card.height
        // A capsule that moved to the bottom has its answer above it.
        if y < area.minY { y = max(area.minY, min(capsule.maxY + gap, area.maxY - card.height)) }
        return Placement(card: CGRect(x: x, y: y, width: card.width, height: card.height))
    }

    /// A point from the brain, origin at the top left of the main display, in AppKit's coordinates.
    static func appKitPoint(_ point: CGPoint, mainHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: mainHeight - point.y) }
}

/// The frosted-glass look. Light values are the design's; dark ones mirror them.
enum BubbleStyle {
    static let fontSize: CGFloat = 15
    /// 1.55 line height at 15 points.
    static let lineSpacing: CGFloat = 5.3
    static let paragraphSpacing: CGFloat = 8
    static let radius: CGFloat = 21
    static let padding = EdgeInsets(top: 16, leading: 20, bottom: 18, trailing: 20)
    static let close: CGFloat = 24, closeOffset: CGFloat = 10

    static func closeFill(_ scheme: ColorScheme, hovered: Bool) -> Color {
        scheme == .dark ? Color(red: 72 / 255, green: 72 / 255, blue: 76 / 255).opacity(hovered ? 1 : 0.95) : .white.opacity(hovered ? 1 : 0.9)
    }
    static func closeGlyph(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 229 / 255, green: 229 / 255, blue: 234 / 255) : Color(red: 58 / 255, green: 58 / 255, blue: 60 / 255)
    }
}

@MainActor final class BubbleModel: ObservableObject {
    @Published var text = ""
    @Published var figure: [FigurePart] = []
    /// The pointer is over the card or its close button.
    @Published var hovering = false
}

/// The answer, paragraph by paragraph, as frosted glass. Nothing else: no title, no buttons until the pointer is over it.
struct AnswerCard: View {
    let text: String

    /// Blank lines part paragraphs; a single line break stays inside one.
    static func paragraphs(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
    }

    /// Bold, italics, code and links from the model; bold is semibold, as in the design. Anything else stays plain text.
    static func styled(_ text: String) -> AttributedString {
        var styled = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        let strong = styled.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map(\.range)
        for range in strong { styled[range].font = .system(size: BubbleStyle.fontSize, weight: .semibold) }
        return styled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BubbleStyle.paragraphSpacing) {
            ForEach(Array(Self.paragraphs(text).enumerated()), id: \.offset) { _, paragraph in
                Text(Self.styled(paragraph))
                    .font(.system(size: BubbleStyle.fontSize))
                    .lineSpacing(BubbleStyle.lineSpacing)
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(BubbleStyle.padding)
        .frame(width: BubbleLayout.width)
    }
}

struct AnswerBubbleView: View {
    @ObservedObject var bubble: BubbleModel
    @Environment(\.visiPalette) private var palette
    let copy: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var closeHovered = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            card.padding(.top, BubbleStyle.closeOffset).padding(.leading, BubbleStyle.closeOffset)
            closeButton
        }
        // The close button sits outside the card, so both count as the card for hovering.
        .background(HoverTracker { bubble.hovering = $0 })
        .padding(EdgeInsets(top: BubbleLayout.insets.top - BubbleStyle.closeOffset, leading: BubbleLayout.insets.left - BubbleStyle.closeOffset,
                            bottom: BubbleLayout.insets.bottom, trailing: BubbleLayout.insets.right))
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: BubbleStyle.radius, style: .continuous)
        return ScrollView {
            VStack(spacing: 0) {
                if !bubble.figure.isEmpty {
                    FigureView(parts: bubble.figure)
                        .frame(width: 400, height: BubbleLayout.figureHeight)
                        .padding(.top, BubbleStyle.padding.top)
                }
                AnswerCard(text: bubble.text)
            }
        }
        .frame(width: BubbleLayout.width)
        .frame(maxHeight: BubbleLayout.maxTextHeight + BubbleStyle.padding.top + BubbleStyle.padding.bottom)
        .fixedSize(horizontal: false, vertical: true)
        .hudGlass(in: shape)
        .overlay(alignment: .top) {
            Capsule().fill(LinearGradient(colors: [.clear, palette.first, palette.highlight, palette.last, .clear],
                                          startPoint: .leading, endPoint: .trailing))
                .frame(width: 94, height: 1.5)
                .accessibilityHidden(true)
        }
        .contextMenu { Button("Copy", action: copy) }
        .accessibilityElement(children: bubble.figure.isEmpty ? .combine : .contain)
        .accessibilityLabel("Answer")
        .accessibilityValue(bubble.text)
        .accessibilityAction(named: "Copy", copy)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(BubbleStyle.closeGlyph(scheme))
                .frame(width: BubbleStyle.close, height: BubbleStyle.close)
                .background(BubbleStyle.closeFill(scheme, hovered: closeHovered), in: Circle())
                .overlay(Circle().strokeBorder(scheme == .dark ? .white.opacity(0.18) : .black.opacity(0.18), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { closeHovered = $0 }
        .opacity(bubble.hovering ? 1 : 0)
        .scaleEffect(bubble.hovering || reduceMotion ? 1 : 0.85)
        .animation(.easeInOut(duration: 0.15), value: bubble.hovering)
        .accessibilityLabel("Close answer")
    }
}

/// Mouse enter and exit for a window that is never key: SwiftUI's own hover follows the key window only.
struct HoverTracker: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) { view.changed = changed }

    final class TrackingView: NSView {
        var changed: ((Bool) -> Void)?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
        // Clicks belong to the card and its button above this view.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Never takes the keyboard: the next task must type into the user's app, not into this.
final class BubblePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the model's answer next to what it is about, until the user closes it, the next task starts or the session ends.
/// Glance's own windows are left out of every screenshot, so the model never sees it.
@MainActor final class AnswerBubbleController {
    private let model: AppModel
    private let state: HUDController
    private let capsule: () -> CGRect
    private let guidance: AnswerGuidance
    private var card = CGRect.zero
    private let bubble = BubbleModel()
    private let panel: BubblePanel
    private var watches: Set<AnyCancellable> = []
    /// The run whose answer the user closed. It is not shown again.
    private var closedRun: Int?
    private var hiddenByUser = false

    init(model: AppModel, state: HUDController, guidance: AnswerGuidance, capsule: @escaping () -> CGRect) {
        self.guidance = guidance
        (self.model, self.state, self.capsule) = (model, state, capsule)
        panel = BubblePanel(contentRect: CGRect(x: 0, y: 0, width: BubbleLayout.width, height: 120),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The card draws its own shadow, as the design has it.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.setAccessibilityLabel("Glance answer")
        CapturePrivacy.apply(to: panel)
        let view = AnswerBubbleView(bubble: bubble, copy: { [weak self] in self?.copy() }, close: { [weak self] in self?.close() })
        panel.contentViewController = NSHostingController(rootView: view.modifier(VisiTheme(colors: state.colors)))
        model.$hud.removeDuplicates().combineLatest(model.$mode).receive(on: RunLoop.main)
            .sink { [weak self] hud, mode in
                guard let self, hud == model.hud, mode == model.mode else { return }
                if !hud.isActive && hud.run == 0 { closedRun = nil }
                update(hud: hud, live: mode == .live)
            }
            .store(in: &watches)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bubble.text, forType: .string)
    }

    private func close() {
        closedRun = model.hud.run
        update(hud: model.hud, live: model.mode == .live)
    }

    private func update(hud: HUDState, live: Bool) {
        guard live, hud.phase == .answered, let text = hud.detail, closedRun != hud.run else {
            guidance.dismiss()
            panel.orderOut(nil)
            bubble.hovering = false
            if !bubble.figure.isEmpty { bubble.figure = [] }
            state.answerOpen = false
            return
        }
        bubble.figure = hud.figure
        show(text, anchor: hud.anchor)
        guidance.open(run: hud.run)
    }

    func avoid(_ marks: [ScreenMark]) {
        guard !bubble.hovering, let main = NSScreen.screens.first else { return }
        let visible = main.visibleFrame
        let height = main.frame.height
        func flip(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX, y: height - box.maxY, width: box.width, height: box.height)
        }
        let captions = AnnotationLayout.captions(marks, visible: flip(visible)).compactMap { $0 }
        let obstacles = marks.map { AnnotationLayout.bounds($0).insetBy(dx: -8, dy: -8) }
            + captions + marks.map { CGRect(origin: $0.target, size: .zero).insetBy(dx: -48, dy: -48) }
        let next = BubbleLayout.avoiding(obstacles.map(flip) + [capsule()], current: card, in: visible)
        guard next.card != card else { return }
        card = next.card
        panel.setFrame(next.frame, display: true)
    }

    private func show(_ text: String, anchor: CGPoint?) {
        bubble.text = text
        let size = Self.cardSize(text, hasFigure: !bubble.figure.isEmpty)
        let main = NSScreen.screens.first
        let placement: BubbleLayout.Placement
        if let anchor, let main {
            let point = BubbleLayout.appKitPoint(anchor, mainHeight: main.frame.height)
            let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? main
            placement = BubbleLayout.place(size, near: point, in: screen.visibleFrame)
        } else {
            let visible = (NSScreen.main ?? main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            placement = BubbleLayout.place(size, below: capsule(), in: visible)
        }
        card = placement.card
        panel.setFrame(placement.frame, display: true)
        if !hiddenByUser { panel.orderFrontRegardless() }
        state.answerOpen = true
    }

    /// Hides or restores the answer card without closing it.
    func setHidden(_ hidden: Bool) {
        guard hiddenByUser != hidden else { return }
        hiddenByUser = hidden
        if hidden { panel.orderOut(nil) }
        else { update(hud: model.hud, live: model.mode == .live) }
    }

    /// How big the card is, without the room around it. Long answers stop at the height where they start to scroll.
    static func cardSize(_ text: String, hasFigure: Bool = false) -> CGSize {
        let host = NSHostingController(rootView: AnswerCard(text: text))
        let height = host.sizeThatFits(in: CGSize(width: BubbleLayout.width, height: 10_000)).height
        let illustration = hasFigure ? BubbleLayout.figureHeight + BubbleStyle.padding.top : 0
        let most = BubbleLayout.maxTextHeight + BubbleStyle.padding.top + BubbleStyle.padding.bottom
        return CGSize(width: BubbleLayout.width, height: ceil(min(height + illustration, most)))
    }
}
