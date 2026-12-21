import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SkySteerCore

/// All posting is synchronous. The same marker identifies every event in this sink's tap.
public final class EventSink: PreparedInputSink, @unchecked Sendable {
    let marker = Int64.random(in: 1...Int64.max)
    private let lock = NSLock()
    private var monitor: CFMachPort?
    private var observed = false

    public init() {}

    func attach(_ port: CFMachPort) throws {
        try lock.withLock {
            guard monitor == nil else { throw Rejection.unavailable }
            monitor = port
            observed = false
        }
    }

    func observedInput(_ port: CFMachPort) {
        lock.withLock { if monitor === port { observed = true } }
    }

    func detach(_ port: CFMachPort) {
        lock.withLock {
            guard monitor === port else { return }
            monitor = nil
            observed = false
        }
    }

    public func perform(_ action: InputAction) throws {
        try prepare(action)()
    }

    package func checkListening() throws { _ = try listeningPort() }

    private func listeningPort() throws -> CFMachPort {
        guard let port = lock.withLock({ observed ? monitor : nil }),
              CGEvent.tapIsEnabled(tap: port),
              AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Rejection.listeningLost }
        return port
    }

    package func prepare(_ action: InputAction, destination: PointerDestination? = nil) throws -> @Sendable () throws -> Void {
        let port = try listeningPort()
        guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
        let delivery = try delivery(for: action, destination: destination)
        if case .systemPointer(let target, let events) = delivery {
            // AppKit hit testing may take time. Keep it outside the gate lock.
            guard Thread.isMainThread, let point = events.first?.location else { throw Rejection.inputFailed }
            try MainActor.assumeIsolated {
                let screen = CGDisplayBounds(CGMainDisplayID())
                let cocoa = Self.appKitPoint(point, primary: screen)
                let hit = NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0)
                try Self.checkRecipient(target, hit: hit, front: NSWorkspace.shared.frontmostApplication?.processIdentifier)
            }
        }
        let release: Bool
        if case .dragUp = action { release = true } else { release = false }
        let batch = Batch(delivery: delivery, port: port)
        return { [self] in
            try lock.withLock {
                // A prebuilt mouse-up must still drain if the tap was disabled mid-gesture.
                guard release || (monitor === batch.port && observed && CGEvent.tapIsEnabled(tap: batch.port)) else {
                    throw Rejection.listeningLost
                }
                switch batch.delivery {
                case .keyboard(let events):
                    guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
                    try Self.deliverKeyboard(events, held: CGEventSource.flagsState(.hidSystemState)) {
                        $0.post(tap: .cghidEventTap)
                    }
                case .pointer(let pid, let events):
                    for event in events { event.postToPid(pid) }
                case .systemPointer(_, let events):
                    guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
                    let held = [CGMouseButton.left, .right, .center].contains {
                        CGEventSource.buttonState(.hidSystemState, button: $0)
                    }
                    try Self.deliverSystemPointer(events, busy: held) { $0.post(tap: .cghidEventTap) }
                }
            }
        }
    }

    /// Do not release the user's held modifier or accidentally form a different shortcut.
    /// A matching hold (e.g. the Command talk key during early navigation) needs just the key pair.
    /// All checks precede the first post, so cancellation cannot strand a pressed modifier.
    static func deliverKeyboard(_ events: [CGEvent], held: CGEventFlags, send: (CGEvent) -> Void) throws {
        let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        let pressed = held.intersection(modifiers)
        if !pressed.isEmpty {
            guard let key = events.first(where: { $0.type == .keyDown }),
                  key.flags.intersection(modifiers) == pressed else { throw Rejection.inputFailed }
        }
        for event in events where pressed.isEmpty || event.type != .flagsChanged { send(event) }
    }

    static func alignment(for action: InputAction, destination: PointerDestination?) -> CGPoint? {
        guard destination?.alignCursor == true else { return nil }
        switch action {
        case .move(let point), .click(let point, 1), .rightClick(let point): return point
        default: return nil
        }
    }

    /// Only the AppKit hit test uses a lower-left origin. Quartz events
    /// already use global display points, including on Retina displays.
    static func appKitPoint(_ point: CGPoint, primary: CGRect) -> CGPoint {
        CGPoint(x: point.x, y: primary.maxY - point.y)
    }

    static func checkRecipient(_ target: PointerDestination, hit: Int, front: pid_t?) throws {
        guard target.pid == front, target.window == hit else { throw Rejection.windowChanged }
    }

    static func deliverSystemPointer(_ events: [CGEvent], busy: Bool, send: (CGEvent) -> Void) throws {
        guard !busy else { throw Rejection.inputFailed }
        // Dispatch the ordered sequence under the gate. Never retry a click
        // through a second transport or leave a button down on cancellation.
        for event in events { send(event) }
    }

    private struct Batch: @unchecked Sendable {
        let delivery: Delivery
        let port: CFMachPort
    }

    enum Delivery {
        case keyboard([CGEvent])
        case pointer(pid_t, [CGEvent])
        case systemPointer(PointerDestination, [CGEvent])
    }

    // CGEvent.postToPid skips WindowServer's global hit testing. AppKit needs
    // both the actual window number and a top-left-relative point. The public
    // under-mouse fields alone leave locationInWindow at the window corner.
    // Resolve the undocumented Core Graphics accessor at runtime so a missing
    // symbol disables pointer delivery without preventing the app from starting.
    private typealias SetLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetLocation? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetLocation.self)
    }()

    /// System routing requires an explicitly aligned foreground target.
    func delivery(for action: InputAction, destination: PointerDestination?) throws -> Delivery {
        switch action {
        case .key, .text: return .keyboard(try build(action))
        default: break
        }
        guard let destination, destination.pid > 0, destination.pid != getpid(),
              destination.window > 0, UInt32(exactly: destination.window) != nil,
              destination.origin.x.isFinite, destination.origin.y.isFinite else { throw Rejection.unknownTarget }
        if let point = Self.alignment(for: action, destination: destination) {
            // Let WindowServer convert the global location for the receiving
            // window. A real move also updates hover tracking before down/up.
            var events = try build(.move(point))
            if case .move = action {} else { events += try build(action) }
            return .systemPointer(destination, events)
        }
        guard let setLocation = Self.setWindowLocation, let number = CGEventField(rawValue: 51) else {
            throw Rejection.inputFailed
        }
        let events = try build(action)
        let id = Int64(destination.window)
        for event in events {
            let local = CGPoint(x: event.location.x - destination.origin.x, y: event.location.y - destination.origin.y)
            event.setIntegerValueField(number, value: id)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: id)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: id)
            setLocation(event, local)
            guard NSEvent(cgEvent: event)?.windowNumber == destination.window else { throw Rejection.inputFailed }
        }
        return .pointer(destination.pid, events)
    }

    func build(_ action: InputAction) throws -> [CGEvent] {
        func mouse(_ type: CGEventType, _ button: CGMouseButton, _ point: CGPoint, _ count: Int = 1) throws -> CGEvent {
            guard point.x.isFinite, point.y.isFinite,
                  let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                      mouseButton: button) else { throw Rejection.inputFailed }
            event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            event.flags = []
            return event
        }

        let events: [CGEvent]
        switch action {
        case .click(let point, let count):
            guard (1...2).contains(count) else { throw Rejection.invalid }
            events = try [mouse(.leftMouseDown, .left, point, count), mouse(.leftMouseUp, .left, point, count)]
        case .rightClick(let point):
            events = try [mouse(.rightMouseDown, .right, point), mouse(.rightMouseUp, .right, point)]
        case .move(let point): events = try [mouse(.mouseMoved, .left, point, 0)]
        case .dragDown(let point): events = try [mouse(.leftMouseDown, .left, point)]
        case .dragMove(let point): events = try [mouse(.leftMouseDragged, .left, point)]
        case .dragUp(let point): events = try [mouse(.leftMouseUp, .left, point)]
        case .scroll(let point, let lines):
            guard (-30...30).contains(lines), lines != 0, point.x.isFinite, point.y.isFinite,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                      wheel1: Int32(-lines), wheel2: 0, wheel3: 0) else { throw Rejection.invalid }
            event.location = point
            event.flags = []
            events = [event]
        case .key(let chord): events = try Self.shortcut(chord)
        case .text(let text): events = try Self.characters(text)
        }
        for event in events { event.setIntegerValueField(.eventSourceUserData, value: marker) }
        return events
    }

    private static func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags = []) throws -> CGEvent {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
            throw Rejection.inputFailed
        }
        event.flags = flags
        return event
    }

    private static func characters(_ text: String) throws -> [CGEvent] {
        guard !text.isEmpty, text.count <= 8, text.utf16.count <= 20,
              !text.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { throw Rejection.invalid }
        // Some controls consume just the first character of a Unicode event. Keep the
        // checked batch intact, but give each grapheme its own key-down and key-up.
        return try text.flatMap { character in
            let units = Array(character.utf16)
            return try [true, false].map { down in
                let event = try key(0, down: down)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                return event
            }
        }
    }

    private static let modifierKeys: [(name: KeyChord.Modifier, code: Int, flags: CGEventFlags)] = [
        (.cmd, kVK_Command, [.maskCommand, .init(rawValue: UInt64(NX_DEVICELCMDKEYMASK))]),
        (.shift, kVK_Shift, [.maskShift, .init(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))]),
        (.opt, kVK_Option, [.maskAlternate, .init(rawValue: UInt64(NX_DEVICELALTKEYMASK))]),
        (.ctrl, kVK_Control, [.maskControl, .init(rawValue: UInt64(NX_DEVICELCTLKEYMASK))]),
    ]

    private static func shortcut(_ chord: KeyChord) throws -> [CGEvent] {
        guard !SafetyPolicy.isBlocked(chord), let code = codes[chord.key] else { throw Rejection.blockedKey }
        var requested = chord.modifiers
        if chord.key == "plus" { requested.insert(.shift) }
        // Modifier key codes generate flagsChanged events. Some apps track these
        // transitions separately from the flags attached to the ordinary key.
        let modifiers = modifierKeys.filter { requested.contains($0.name) }
        var events: [CGEvent] = [], flags: CGEventFlags = []
        for modifier in modifiers {
            flags.formUnion(modifier.flags)
            events.append(try key(CGKeyCode(modifier.code), down: true, flags: flags))
        }
        var keyFlags = flags
        if chord.key.hasPrefix("numpad") { keyFlags.insert(.maskNumericPad) }
        if chord.key == "forwarddelete" || functionKeys.contains(chord.key) { keyFlags.insert(.maskSecondaryFn) }
        events.append(try key(code, down: true, flags: keyFlags))
        events.append(try key(code, down: false, flags: keyFlags))
        for modifier in modifiers.reversed() {
            flags.subtract(modifier.flags)
            events.append(try key(CGKeyCode(modifier.code), down: false, flags: flags))
        }
        return events
    }

    private static let codes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "o": 31, "u": 32, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38, "k": 40,
        "n": 45, "m": 46, "tab": 48, "space": 49, "delete": 51, "escape": 53, "home": 115,
        "pageup": 116, "end": 119, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        "equal": 24, "plus": 24, "minus": 27, "bracketright": 30, "bracketleft": 33, "quote": 39, "semicolon": 41,
        "backslash": 42, "comma": 43, "slash": 44, "period": 47, "grave": 50, "forwarddelete": 117,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "numpaddecimal": 65, "numpadmultiply": 67, "numpadplus": 69, "numpaddivide": 75, "numpadenter": 76,
        "numpadminus": 78, "numpad0": 82, "numpad1": 83, "numpad2": 84, "numpad3": 85, "numpad4": 86,
        "numpad5": 87, "numpad6": 88, "numpad7": 89, "numpad8": 91, "numpad9": 92,
    ]

    private static let functionKeys = Set((1...12).map { "f\($0)" })
}
