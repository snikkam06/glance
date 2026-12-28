import Carbon
import Foundation

/// A system-wide shortcut that hides or restores every Glance overlay at once.
/// Carbon hot keys work while another app has focus and do not need Accessibility;
/// the key combination is swallowed instead of reaching the task page.
@MainActor final class OverlayHotkey {
    static let shortcut = "⌃⌥⌘H"

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let onPress: () -> Void

    /// Whether ⌃⌥⌘H was registered. False when another app already owns the combination.
    var isRegistered: Bool { hotKey != nil }

    init(onPress: @escaping () -> Void) {
        self.onPress = onPress
        install()
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    func stop() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    private func install() {
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let hotkey = Unmanaged<OverlayHotkey>.fromOpaque(userData).takeUnretainedValue()
            // The application event target delivers hot-key events on the main thread, so handle
            // them inline instead of queueing a block that could outlive stop() or the object.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard hotkey.hotKey != nil else { return }
                    hotkey.onPress()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard hotkey.hotKey != nil else { return }
                        hotkey.onPress()
                    }
                }
            }
            return noErr
        }, 1, &kind, pointer, &handler)
        guard status == noErr else {
            handler = nil
            return
        }
        let identifier = EventHotKeyID(signature: OSType(0x474C_4E43), id: 1)
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_H), modifiers, identifier, GetApplicationEventTarget(), 0, &hotKey)
        guard registered == noErr else {
            // Another app may already own ⌃⌥⌘H. Drop the handler so nothing is left half-installed.
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            hotKey = nil
            return
        }
    }
}
