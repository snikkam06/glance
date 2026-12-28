import AppKit
import SkySteerCore

/// Leaves Glance out of other apps' screen captures while **Hide Glance from screen capture** is on.
///
/// `sharingType = .none` asks macOS to leave a window out of screen shares and recordings where the
/// capture path honors it; `readOnly` is the normal default when the setting is off. Some newer
/// ScreenCaptureKit-based recorders can still include a non-shareable window, so the UI wording
/// says "where supported".
@MainActor enum CapturePrivacy {
    private static var observers: [NSObjectProtocol] = []
    private static var timer: Timer?
    /// How many menus are tracking. Nested menus (submenus) each post begin/end, so the timer
    /// runs until the outermost menu ends tracking.
    private static var menuTrackingDepth = 0

    private static let originals = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()

    static func apply(to window: NSWindow?) {
        guard let window else { return }
        if CompatibilitySettings.hidesFromScreenCapture {
            if window.sharingType != .none {
                if originals.object(forKey: window) == nil {
                    originals.setObject(NSNumber(value: window.sharingType.rawValue), forKey: window)
                }
                window.sharingType = .none
            }
        } else if let previous = originals.object(forKey: window) {
            originals.removeObject(forKey: window)
            if window.sharingType == .none, let original = NSWindow.SharingType(rawValue: previous.uintValue) {
                window.sharingType = original
            }
        }
        if let sheet = window.attachedSheet { apply(to: sheet) }
    }

    static func apply(to window: NSWindow) { apply(to: Optional(window)) }

    static func refresh() {
        guard let app = NSApp else { return }
        for window in app.windows { apply(to: window) }
    }

    /// Watches transient windows too: SwiftUI context menus, popovers, tooltips and save sheets are
    /// created after launch. Window notifications catch normal windows, sheets and popovers
    /// immediately. Menus are not announced through window notifications, so a short timer in the
    /// common run-loop modes runs only while a menu is tracking; nothing polls while Glance is idle.
    static func setMonitoring(_ enabled: Bool) {
        if enabled {
            guard observers.isEmpty else { return }
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didBecomeMainNotification,
                NSWindow.didExposeNotification,
                NSWindow.didUpdateNotification,
                NSWindow.didChangeScreenNotification,
                NSMenu.didBeginTrackingNotification,
                NSMenu.didEndTrackingNotification,
            ]
            for name in names {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                    MainActor.assumeIsolated {
                        guard CompatibilitySettings.hidesFromScreenCapture else { return }
                        if note.name == NSMenu.didBeginTrackingNotification {
                            menuTrackingDepth += 1
                            startMenuTimer()
                            refresh()
                        } else if note.name == NSMenu.didEndTrackingNotification {
                            menuTrackingDepth = max(0, menuTrackingDepth - 1)
                            if menuTrackingDepth == 0 { stopMenuTimer() }
                            refresh()
                        } else if let window = note.object as? NSWindow {
                            apply(to: window)
                        } else {
                            refresh()
                        }
                    }
                }
                observers.append(token)
            }
            refresh()
        } else {
            stopMenuTimer()
            menuTrackingDepth = 0
            for token in observers { NotificationCenter.default.removeObserver(token) }
            observers.removeAll()
        }
    }

    private static func startMenuTimer() {
        guard timer == nil else { return }
        let tick = Timer(timeInterval: 0.06, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard CompatibilitySettings.hidesFromScreenCapture else { return }
                refresh()
            }
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    private static func stopMenuTimer() {
        timer?.invalidate()
        timer = nil
    }
}
