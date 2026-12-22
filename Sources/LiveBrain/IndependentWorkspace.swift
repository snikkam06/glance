import AppKit
import Carbon.HIToolbox
import SkySteerCore

package enum WorkspaceError: Error {
    case display, windows, busy

    package var message: String {
        switch self {
        case .display: return "macOS could not provide an independent display. Check your display settings and try again."
        case .windows: return "Show the app in a movable window, exit full screen and try again."
        case .busy: return "The previous session is returning its windows. Try again in a moment."
        }
    }
}

/// The user chooses an existing process. Only its ordinary, visible, movable
/// windows participate. A menu or utility window follows its parent.
@MainActor package final class IndependentWorkspace {
    private static var reserved = false
    package static var needsRestoration: Bool { reserved || AppDisplay.isRemoving }

    /// A cancelled startup can still be returning a partially moved window.
    package static func finishRestoring() async {
        for _ in 0..<50 where reserved && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        await AppDisplay.finishRemoval()
    }
    private let app: NSRunningApplication
    private var display: AppDisplay?
    private var moved: [Window] = []
    package let displayID: CGDirectDisplayID
    package let bounds: CGRect

    private init(app: NSRunningApplication, display: AppDisplay) {
        self.app = app
        self.display = display
        displayID = display.id
        bounds = CGDisplayBounds(display.id)
    }

    private struct Window {
        let element: AXUIElement
        let original: CGRect
        let monitor: CGRect

        static func read(_ object: AXUIElement, _ attribute: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(object, attribute as CFString, &value) == .success else { return nil }
            return value
        }

        func move(to point: CGPoint) -> Bool {
            var position = point
            guard let value = AXValueCreate(.cgPoint, &position) else { return false }
            return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
        }
    }

    private static func windows(of app: NSRunningApplication) throws -> [Window] {
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        guard let elements = Window.read(root, kAXWindowsAttribute) as? [AXUIElement] else { throw WorkspaceError.windows }
        let monitors = Array(AppDisplay.online().values)
        let visible = WindowList.snapshot().filter { $0.pid == pid && $0.layer == 0 }
        var result: [Window] = []
        for element in elements {
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  Window.read(element, kAXMinimizedAttribute) as? Bool != true,
                  let frame = LiveAccessibility.frame(of: element),
                  visible.contains(where: { $0.bounds.equalToWithinPoint(frame) }),
                  let monitor = monitors.max(by: { frame.overlap($0) < frame.overlap($1) }),
                  frame.intersects(monitor) else { continue }
            var movable: DarwinBoolean = false
            guard Window.read(element, "AXFullScreen") as? Bool != true,
                  AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &movable) == .success,
                  movable.boolValue else { throw WorkspaceError.windows }
            result.append(Window(element: element, original: frame, monitor: monitor))
        }
        guard !result.isEmpty else { throw WorkspaceError.windows }
        return result
    }

    /// Keep the window's position relative to its display where possible.
    /// Leave room for the menu bar, even when the user normally hides it.
    static func position(of frame: CGRect, from source: CGRect, in bounds: CGRect) -> CGPoint? {
        guard !frame.isEmpty, source.intersects(frame), frame.width <= bounds.width,
              frame.height + 32 <= bounds.height else { return nil }
        return CGPoint(x: bounds.minX + min(max(0, frame.minX - source.minX), bounds.width - frame.width),
                       y: bounds.minY + min(max(32, frame.minY - source.minY), bounds.height - frame.height))
    }

    package static func open(application app: NSRunningApplication) async throws -> IndependentWorkspace {
        guard !reserved else { throw WorkspaceError.busy }
        reserved = true
        var workspace: IndependentWorkspace?
        do {
            func validate() throws {
                try Task.checkCancellation()
                guard !app.isTerminated, !app.isHidden, app.activationPolicy == .regular, app.processIdentifier > 0,
                      app.processIdentifier != getpid() else { throw Rejection.unknownTarget }
                if LiveHardLines.isBlocked(bundleID: app.bundleIdentifier) { throw Rejection.blockedApp }
                guard AXIsProcessTrusted(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
                    throw Rejection.unavailable
                }
                guard !IsSecureEventInputEnabled(), LiveAccessibility.focus(in: app.processIdentifier).isPassword != true
                else { throw Rejection.secureField }
            }
            await AppDisplay.finishRemoval()
            try validate()
            let windows = try windows(of: app)
            var size = CGDisplayBounds(CGMainDisplayID()).size
            for window in windows {
                size.width = max(size.width, ceil(window.original.width))
                size.height = max(size.height, ceil(window.original.height) + 48)
            }
            let display = try await AppDisplay.open(size: size)
            let area = IndependentWorkspace(app: app, display: display)
            workspace = area
            for window in windows.reversed() {
                try validate()
                // WindowServer can remember this screen and put the window
                // back while the new display is still being arranged.
                guard let point = position(of: window.original, from: window.monitor, in: area.bounds),
                      let current = LiveAccessibility.frame(of: window.element) else { throw WorkspaceError.windows }
                if !current.equalToWithinPoint(window.original) && !area.bounds.contains(current) {
                    for _ in 0..<15 {
                        try await Task.sleep(for: .milliseconds(40))
                        if let newer = LiveAccessibility.frame(of: window.element), area.bounds.contains(newer) { break }
                    }
                }
                guard let settled = LiveAccessibility.frame(of: window.element),
                      settled.equalToWithinPoint(window.original) || area.bounds.contains(settled) else { throw WorkspaceError.windows }
                area.moved.append(window)
                if area.bounds.contains(settled) { continue }
                try validate()
                guard window.move(to: point) else { throw WorkspaceError.windows }
            }
            for _ in 0..<40 {
                try Task.checkCancellation()
                if windows.allSatisfy({ window in
                    LiveAccessibility.frame(of: window.element).map { area.bounds.contains($0) } == true
                }) {
                    try validate()
                    return area
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw WorkspaceError.windows
        } catch {
            workspace?.restore()
            reserved = false
            throw error
        }
    }

    /// Called synchronously on End Session and Quit. Also rolls back a
    /// partially completed start. Do not move windows the user took back.
    package func restore() {
        guard display != nil else { return }
        var returned: [Window] = []
        if !app.isTerminated {
            for window in moved {
                guard let current = LiveAccessibility.frame(of: window.element), current.intersects(bounds) else { continue }
                returned.append(window)
                _ = window.move(to: window.original.origin)
            }
        }
        moved.removeAll()
        display?.close { [app, returned] in
            // WindowServer can relocate the window a second time while
            // detaching a display. Leave a reclaimed or resized window alone.
            guard !app.isTerminated, !app.isActive else { return }
            for window in returned {
                guard let current = LiveAccessibility.frame(of: window.element),
                      current.size == window.original.size, !current.intersects(window.monitor) else { continue }
                _ = window.move(to: window.original.origin)
            }
        }
        display = nil
        Self.reserved = false
    }
}

private extension CGRect {
    func equalToWithinPoint(_ other: CGRect) -> Bool {
        abs(minX - other.minX) <= 1 && abs(minY - other.minY) <= 1 &&
            abs(width - other.width) <= 1 && abs(height - other.height) <= 1
    }

    func overlap(_ other: CGRect) -> CGFloat {
        let region = intersection(other)
        return region.isNull ? 0 : region.width * region.height
    }
}
