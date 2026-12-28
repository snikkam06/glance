import Foundation
import Vision
import os
import SkySteerCore

/// A typed value is relevant until the next edit or change of target. Stored
/// only for the current instruction. No pending Return is stored or replayed.
struct TypedReview {
    let turn: Int
    let text: String
    let pid: Int32?
    let field: ElementRef?
    var postedAt: Double
    let address: Bool
    let isSearch: Bool

    func permitsImmediateReturn(_ command: LiveCommand, after last: LiveCommand?, in turn: Int) -> Bool {
        address && self.turn == turn && last == .type(text) && command == .key(KeyChord("return")!)
    }

    /// Only a locally bound browser address can be submitted in the same
    /// reply. For search results, the model must see the new highlight too.
    @MainActor func check(desktop: LiveDesktop, focus: LiveTarget, frame: LiveFrame, sameReply: Bool) -> Bool {
        guard let pid, desktop.frontApp()?.pid == pid, focus.isPassword != true else { return false }
        if let field, focus.element != field || !focus.isTextInput { return false }
        if focus.isTextInput, let current = focus.element {
            guard current.pid == pid, desktop.focusedElement() == current else { return false }
            if let value = desktop.text(of: current) {
                if address { return value == text }
                return !sameReply && (isSearch ? value == text : value.contains(text))
            }
        }
        // An opaque control has to be inspected in a *new* screenshot.
        // An unchanged capture with a newer check time cannot show the edit.
        return !sameReply && frame.capturedAt > postedAt
    }
}

extension LiveCommand {
    var pressesReturn: Bool {
        if case .key(let chord) = self { return chord.key == "return" || chord.key == "numpadenter" }
        return false
    }
}

/// Conditions are local, bounded and fail closed. They cannot ask macOS to execute arbitrary code.
enum LiveCondition: Equatable {
    case browser, field, text(String), click(String), invalid

    init?(_ raw: String) {
        let line = Step.normalize(raw).trimmingCharacters(in: .whitespaces)
        let name = line.prefix { !$0.isWhitespace }
        let label = String(line.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
        switch name {
        case "await_browser": self = label.isEmpty ? .browser : .invalid
        case "await_field": self = label.isEmpty ? .field : .invalid
        case "await_text", "click_label":
            guard (1...90).contains(label.count), !label.contains(where: \.isNewline) else { self = .invalid; return }
            self = name == "await_text" ? .text(label) : .click(label)
        default:
            guard name.hasPrefix("await_") || name.hasPrefix("click_label") else { return nil }
            self = .invalid
        }
    }

    /// Whether the user's own words contain the label, as whole words of any language.
    static func isNamed(_ label: String, in instructions: [String]) -> Bool {
        func words(_ text: String) -> [String] {
            var found: [String] = []
            let text = normalized(text)
            text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, _, _, _ in word.map { found.append($0) } }
            return found
        }
        let label = words(label)
        guard !label.isEmpty else { return false }
        return instructions.contains { text in
            let text = words(text)
            return text.indices.contains { text[$0...].starts(with: label) }
        }
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

extension LiveTarget {
    var isMenuControl: Bool {
        lineage.contains { $0.pid == pid && ["AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton"].contains($0.role) }
    }
}

struct ConditionalClick {
    let label: String
    let target: ElementRef
    let pixel: CGPoint
    let frame: LiveFrame
    let windows: [WindowStamp]

    static func matches(_ target: LiveTarget, label: String, pid: Int32) -> Bool {
        target.pid == pid && target.element?.pid == pid && target.isPassword == false &&
        (target.isMenuControl || target.lineage.contains { $0.pid == pid && ["AXButton", "AXLink", "AXTab"].contains($0.role) }) &&
        LiveCondition.normalized(target.label) == LiveCondition.normalized(label)
    }
}

enum LocalRecognition {
    private static let busy = OSAllocatedUnfairLock(initialState: false)
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var points: [CGPoint]?
        var result: [CGPoint]? { lock.withLock { points } }
        func complete(_ points: [CGPoint]) { lock.withLock { self.points = points } }
    }
    /// Return only matching positions. Never keep other OCR output, send text, or write a file.
    static func find(_ label: String, in frame: LiveFrame) async -> [CGPoint] {
        let jpeg = frame.jpeg, size = frame.geometry.pixels
        // Never queue stale work or make a stopped task wait for a cold Vision service.
        let acquired = busy.withLock { running in
            guard !running else { return false }
            running = true
            return true
        }
        guard acquired else { return [] }
        let result = ResultBox()
        let deadline = nowMs() + 350
        Task.detached(priority: .userInitiated) {
            defer { busy.withLock { $0 = false } }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(data: jpeg, options: [:])
            do { try handler.perform([request]) } catch { result.complete([]); return }
            // Fast Vision can assign a clean, exact reading 0.5. A click also needs an independent AX match.
            result.complete((request.results ?? []).compactMap { item -> CGPoint? in
                guard let text = item.topCandidates(1).first, text.confidence >= 0.5,
                      LiveCondition.normalized(text.string) == LiveCondition.normalized(label) else { return nil }
                return CGPoint(x: item.boundingBox.midX * size.width, y: (1 - item.boundingBox.midY) * size.height)
            })
        }
        while !Task.isCancelled, nowMs() < deadline {
            if let points = result.result { return points }
            do { try await Task.sleep(for: .milliseconds(6)) } catch { break }
        }
        return []
    }
}

@MainActor extension LiveBrain {
    enum Match {
        case ready, field(ElementRef), click(ConditionalClick), unavailable
    }

    static func resolve(_ condition: LiveCondition, frames: LiveFrameSource, desktop: LiveDesktop,
                        expectedPID: Int32?, geometry: LiveGeometry, earliest: Double?, patience: Double? = nil, valid: () -> Bool,
                        timeout: Double = 1650) async -> Match {
        guard let pid = expectedPID, condition != .invalid, desktop.applicationPID == geometry.applicationPID,
              geometry.applicationPID == nil || geometry.applicationPID == pid else { return .unavailable }
        let limit = nowMs() + timeout
        let filtered = geometry.applicationPID == nil ? nil : frames as? LiveScreen
        var requestedRefresh = false, requestedConfirmation = false
        var previous: LiveFrame?, scanned: LiveFrame?, points: [CGPoint] = []
        var focused: ElementRef?, focusCheck = 0.0, since = nowMs()
        func safe() -> Bool {
            guard valid(), !Task.isCancelled, nowMs() < limit, let app = desktop.frontApp(),
                  app.pid == pid, app.pid != getpid(), !desktop.ownsKeyboard, !desktop.secureInput,
                  !LiveHardLines.isBlocked(bundleID: app.bundleID),
                  desktop.display() == geometry.display else { return false }
            return true
        }
        while safe() {
            let checked = frames.checkedAt
            guard let frame = frames.latest, frame.geometry == geometry else { return .unavailable }
            let fresh = checked >= (earliest ?? 0) && nowMs() - checked < 350
            // A quiet popup can stop drawing while the model reads it.
            // One filtered refresh can provide evidence, never permission.
            if !fresh, !requestedRefresh, let filtered, nowMs() >= (earliest ?? 0) + 35 {
                requestedRefresh = true
                filtered.requestRefresh(for: geometry)
            }
            if fresh {
                switch condition {
                case .invalid: return .unavailable
                case .browser:
                    if let id = desktop.frontApp()?.bundleID, VoiceNavigation.browsers.contains(id),
                       desktop.windows().contains(where: { $0.pid == pid && !$0.isOwn && $0.layer == 0 }),
                       desktop.focus().isPassword != true { return .ready }
                case .field:
                    let target = desktop.focus()
                    if target.isPassword == true { return .unavailable }
                    if target.isPassword == false, target.isTextInput, target.pid == pid, let element = target.element, element.pid == pid {
                        // A single frozen capture after a shortcut cannot authorize typing.
                        if focused == element, nowMs() - since >= 24 {
                            if earliest == nil || checked > focusCheck { return .field(element) }
                            if !requestedConfirmation, let filtered {
                                requestedConfirmation = true
                                filtered.requestRefresh(for: geometry)
                            }
                        }
                        if focused != element { focused = element; since = nowMs(); focusCheck = checked }
                    } else { focused = nil }
                case .text(let label), .click(let label):
                    // Coalesce transitions before running Vision. One OCR job at a time.
                    if previous == nil || previous!.differsMaterially(from: frame) {
                        previous = frame
                        since = nowMs()
                    }
                    // A result can settle while the next line streams. Count only
                    // checks of this exact capture, drawn after the preceding input.
                    if nowMs() - since >= 35 || frame.held(for: 35, checkedAt: checked, after: earliest) {
                        if scanned == nil || scanned!.id != frame.id {
                            guard desktop.focus().isPassword != true else { return .unavailable }
                            scanned = frame
                            points = await desktop.locations(of: label, in: frame)
                        }
                        guard safe(), let current = frames.latest, current.geometry == geometry, nowMs() - frames.checkedAt < 350 else { return .unavailable }
                        if points.count == 1, let pixel = points.first,
                           let point = geometry.point(pixel.x, pixel.y),
                           !current.differsMaterially(from: frame),
                           let fraction = QuickGuard.changedFraction(frame, current, at: pixel), fraction <= QuickGuard.maxChangedFraction {
                            if case .text = condition { return .ready }
                            let windows = desktop.windows()
                            let target = desktop.target(at: point)
                            // A menu can extend beyond its app's normal window. Require the menu
                            // itself to belong to the foreground app, even over another document.
                            let hit = WindowList.hit(at: point, in: windows)
                            let owner = target.isMenuControl ? hit.receiver(desktop.pointerWindow(at: point)) : hit.top
                            guard owner?.receivesPointer(for: pid, target: target, display: geometry.display) == true,
                                  ConditionalClick.matches(target, label: label, pid: pid),
                                  let element = target.element else { return .unavailable }
                            return .click(ConditionalClick(label: label, target: element, pixel: pixel, frame: frame, windows: windows))
                        }
                        if points.count > 1 { return .unavailable }
                        // The input has changed the screen, it has come to rest, and the label is not on it.
                        if let patience, points.isEmpty, let earliest, frame.capturedAt > earliest, nowMs() - since >= patience { return .unavailable }
                    }
                }
            }
            do { try await Task.sleep(for: .milliseconds(18)) } catch { return .unavailable }
        }
        return .unavailable
    }
}
