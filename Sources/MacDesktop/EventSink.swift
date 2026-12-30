import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SkySteerCore

/// Natural-looking timing for synthetic input. Tests may shorten the ranges.
struct HumanInputTiming: Sendable {
    var keyDwell: ClosedRange<Double> = 0.045...0.115
    var clickDwell: ClosedRange<Double> = 0.055...0.125

    static let natural = HumanInputTiming()

    private func sample(_ range: ClosedRange<Double>) -> Double {
        let lower = max(0, range.lowerBound), upper = max(lower, range.upperBound)
        return lower == upper ? lower : Double.random(in: lower...upper)
    }

    func keyHold() -> Double { sample(keyDwell) }
    func clickHold() -> Double { sample(clickDwell) }
}

/// All posting is synchronous. The same marker identifies every event in this sink's tap.
public final class EventSink: SystemPointerSink, @unchecked Sendable {
    let marker = Int64.random(in: 1...Int64.max)
    private let lock = NSLock()
    private var monitor: CFMachPort?
    private var observed = false

    // Retain the instance for the whole session. Termination must never
    // convert a background keyboard action into a system-wide keystroke.
    private let application: NSRunningApplication?
    package let applicationPID: pid_t?
    private let display: (id: CGDirectDisplayID, bounds: CGRect)?
    /// Paced input: hold keys and mouse buttons briefly and separate events in time.
    let humanizeInput: Bool
    /// Shortened in unit tests; natural timing in the app.
    var timing = HumanInputTiming.natural

    public init(application: NSRunningApplication? = nil, displayID: CGDirectDisplayID? = nil,
                humanizeInput: Bool = false) {
        self.application = application
        self.humanizeInput = humanizeInput
        applicationPID = application?.processIdentifier
        display = displayID.map { ($0, CGDisplayBounds($0)) }
    }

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

    package var pointerLocation: CGPoint? { CGEvent(source: nil)?.location }

    private static var mouseBusy: Bool {
        [CGMouseButton.left, .right, .center].contains {
            CGEventSource.buttonState(.hidSystemState, button: $0)
        }
    }

    /// Move the desktop pointer and deliver a real `mouseMoved` event at the point, so
    /// browser pages and activity monitors see the curved path instead of a teleport.
    package func positionPointer(at point: CGPoint) throws {
        guard humanizeInput, application == nil, display == nil else { throw Rejection.invalid }
        guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
        guard !Self.mouseBusy else { throw Rejection.inputFailed }
        let event = try Self.mouseMovedEvent(at: point, marker: marker)
        event.post(tap: .cghidEventTap)
    }

    /// Native menus track hover on every move, so their approach stays quiet until the final move.
    package func warpPointer(at point: CGPoint) throws {
        guard humanizeInput, application == nil, display == nil else { throw Rejection.invalid }
        guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
        guard !Self.mouseBusy, CGWarpMouseCursorPosition(point) == .success else { throw Rejection.inputFailed }
    }

    static func mouseMovedEvent(at point: CGPoint, marker: Int64) throws -> CGEvent {
        guard point.x.isFinite, point.y.isFinite,
              let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: point, mouseButton: .left) else {
            throw Rejection.inputFailed
        }
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        return event
    }

    private func listeningPort() throws -> CFMachPort {
        guard let port = lock.withLock({ observed ? monitor : nil }),
              CGEvent.tapIsEnabled(tap: port),
              AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Rejection.listeningLost }
        return port
    }

    private func validateApplication() throws {
        guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
        guard (display == nil) == (application == nil) else { throw Rejection.displayChanged }
        if let display {
            guard !display.bounds.isEmpty, display.id != CGMainDisplayID(),
                  CGDisplayIsActive(display.id) != 0, CGDisplayIsInMirrorSet(display.id) == 0,
                  CGDisplayBounds(display.id) == display.bounds else { throw Rejection.displayChanged }
        }
        if let application {
            guard !application.isTerminated, !application.isHidden,
                  application.processIdentifier == applicationPID else { throw Rejection.windowChanged }
            if let id = application.bundleIdentifier, SafetyPolicy.isBlocked(app: id) { throw Rejection.blockedApp }
        }
    }

    /// These notifications change the receiver's local AppKit key-window
    /// state. They never request keyboard focus from WindowServer. Reserve
    /// them for the independent display since apps can raise their windows.
    @MainActor func focusEvent(entering: Bool) throws -> CGEvent {
        let subtype = entering ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
        guard let event = NSEvent.otherEvent(with: .appKitDefined, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
            subtype: subtype.rawValue, data1: 0, data2: 0)?.cgEvent else { throw Rejection.inputFailed }
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        return event
    }

    private struct LocalFocus: @unchecked Sendable {
        let enter: CGEvent, leave: CGEvent
        let port: CFMachPort
    }

    @MainActor package func prepareFocus() throws -> ApplicationFocus? {
        guard display != nil, let application, let pid = applicationPID else { return nil }
        try validateApplication()
        guard !application.isActive else { throw Rejection.focusChanged }
        let pair = try LocalFocus(enter: focusEvent(entering: true), leave: focusEvent(entering: false), port: listeningPort())
        return ApplicationFocus(enter: { [self] in
            try lock.withLock {
                guard monitor === pair.port, observed, CGEvent.tapIsEnabled(tap: pair.port) else { throw Rejection.listeningLost }
                guard !IsSecureEventInputEnabled() else { throw Rejection.secureField }
                guard !application.isTerminated, !application.isHidden, !application.isActive else { throw Rejection.focusChanged }
                pair.enter.postToPid(pid)
            }
        }, leave: {
            // Never deactivate an app the user has since brought forward.
            guard !application.isTerminated, !application.isActive else { return }
            pair.leave.postToPid(pid)
        })
    }

    package func prepare(_ action: InputAction, destination: PointerDestination? = nil) throws -> @Sendable () throws -> Void {
        let batch = try prepareBatch(action, destination: destination)
        return { _ = try batch(nil) }
    }

    package func preparePress(_ action: InputAction, destination: PointerDestination?) throws
        -> (@Sendable () throws -> PendingRelease)? {
        guard humanizeInput else { return nil }
        let delay: Double
        switch action {
        case .click, .rightClick: delay = timing.clickHold()
        case .key: delay = timing.keyHold()
        case .text(let text) where text.count == 1: delay = timing.keyHold()
        default: return nil
        }
        let batch = try prepareBatch(action, destination: destination)
        return {
            guard let release = try batch(delay) else { throw Rejection.invalid }
            return release
        }
    }

    private func prepareBatch(_ action: InputAction, destination: PointerDestination?) throws
        -> @Sendable (Double?) throws -> PendingRelease? {
        let port = try listeningPort()
        try validateApplication()
        let delivery = try delivery(for: action, destination: destination, scopedTo: applicationPID)
        if let display, case .pointer(_, let events) = delivery,
           !events.allSatisfy({ display.bounds.contains($0.location) }) { throw Rejection.outOfBounds }
        if case .systemPointer(let target, let events) = delivery {
            // AppKit hit testing may take time. Keep it outside the gate lock.
            guard Thread.isMainThread, let point = events.first?.location else { throw Rejection.inputFailed }
            try MainActor.assumeIsolated {
                let screen = CGDisplayBounds(CGMainDisplayID())
                let cocoa = PointerDestination.appKitPoint(point, primary: screen)
                let hit = NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0)
                try Self.checkRecipient(target, hit: hit, front: NSWorkspace.shared.frontmostApplication?.processIdentifier)
            }
        }
        let release: Bool
        if case .dragUp = action { release = true } else { release = false }
        let batch = Batch(delivery: delivery, port: port)
        return { [self] delay in
            try lock.withLock {
                // A prebuilt mouse-up must still drain if the tap was disabled mid-gesture.
                guard release || (monitor === batch.port && observed && CGEvent.tapIsEnabled(tap: batch.port)) else {
                    throw Rejection.listeningLost
                }
                guard release || !IsSecureEventInputEnabled() else { throw Rejection.secureField }
                if let application {
                    guard !application.isTerminated else { throw Rejection.windowChanged }
                    guard release || (!application.isHidden && (display == nil || !application.isActive)) else {
                        throw Rejection.focusChanged
                    }
                }
                var events: [CGEvent] = []
                let recipient: pid_t?
                switch batch.delivery {
                case .keyboard(let keys):
                    recipient = nil
                    try Self.deliverKeyboard(keys, held: CGEventSource.flagsState(.hidSystemState)) { events.append($0) }
                case .applicationKeyboard(let pid, let directed), .pointer(let pid, let directed):
                    recipient = pid
                    events = directed
                case .systemPointer(_, let pointer):
                    recipient = nil
                    try Self.deliverSystemPointer(pointer, busy: Self.mouseBusy) { events.append($0) }
                }
                return try Self.dispatch(events, delay: delay) { event in
                    if let recipient { event.postToPid(recipient) }
                    else { event.post(tap: .cghidEventTap) }
                }
            }
        }
    }

    /// The gate serializes access to these prebuilt events, including emergency release.
    private struct Releases: @unchecked Sendable { let events: ArraySlice<CGEvent> }

    // Called synchronously under the gate. All waits belong outside the
    // critical section so takeover can drain a pending release immediately.
    static func dispatch(_ events: [CGEvent], delay: Double?, send: @escaping @Sendable (CGEvent) -> Void)
        throws -> PendingRelease? {
        guard let delay else { events.forEach(send); return nil }
        guard let up = events.firstIndex(where: { [.keyUp, .leftMouseUp, .rightMouseUp].contains($0.type) }),
              up > 0 else { throw Rejection.invalid }
        let releases = Releases(events: events[up...])
        for event in events[..<up] {
            event.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
            send(event)
        }
        return PendingRelease(delay: delay) {
            for event in releases.events {
                event.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
                send(event)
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
                  key.flags.intersection(modifiers) == pressed else { throw Rejection.modifierConflict }
        }
        for event in events where pressed.isEmpty || event.type != .flagsChanged { send(event) }
    }

    static func alignment(for action: InputAction, destination: PointerDestination?) -> CGPoint? {
        guard destination?.alignCursor == true else { return nil }
        switch action {
        case .move(let point), .click(let point, _), .rightClick(let point): return point
        default: return nil
        }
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
        case applicationKeyboard(pid_t, [CGEvent])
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
    func delivery(for action: InputAction, destination: PointerDestination?, scopedTo pid: pid_t? = nil) throws -> Delivery {
        if let pid {
            guard pid > 0, pid != getpid(), destination.map({ $0.pid == pid && !$0.alignCursor }) ?? true
            else { throw Rejection.unknownTarget }
        }
        switch action {
        case .key, .text:
            let events = try build(action)
            if let pid { return .applicationKeyboard(pid, events) }
            return .keyboard(events)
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
        // Custom menus often use the last movement to determine the active
        // row. Stamp the move and the button pair for the same window.
        var events: [CGEvent] = []
        if pid != nil {
            switch action {
            case .click(let point, 1), .rightClick(let point), .dragDown(let point):
                events = try build(.move(point))
            default: break
            }
        }
        events += try build(action)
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
        case .text(let text): events = try Self.characters(text, mappedKeys: humanizeInput)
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

    private static func characters(_ text: String, mappedKeys: Bool) throws -> [CGEvent] {
        guard !text.isEmpty, text.count <= 8, text.utf16.count <= 20,
              !text.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { throw Rejection.invalid }
        // Some controls consume just the first character of a Unicode event. Keep the
        // checked batch intact, but give each grapheme its own key-down and key-up.
        // ASCII also gets its real virtual key and Shift flag so the event's code,
        // keyCode and shiftKey look like a physical key rather than virtual key 0.
        return try text.flatMap { character in
            let units = Array(character.utf16)
            let mapped = mappedKeys ? asciiKeys[character] : nil
            let flags = mapped?.shift == true ? shiftFlags : []
            // Balance synthetic Shift inside this grapheme. The gate drains Shift-up
            // with key-up on interruption. deliverKeyboard omits both transitions
            // when the user already holds Shift.
            var events: [CGEvent] = []
            if !flags.isEmpty { events.append(try key(CGKeyCode(kVK_Shift), down: true, flags: flags)) }
            for down in [true, false] {
                let event = try key(mapped?.code ?? 0, down: down, flags: flags)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                events.append(event)
            }
            if !flags.isEmpty { events.append(try key(CGKeyCode(kVK_Shift), down: false)) }
            return events
        }
    }

    /// Physical US-layout keys for printable ASCII. Shifted characters use the unshifted
    /// key and set Shift; events still carry their Unicode string so layouts keep working.
    private static let asciiKeys: [Character: (code: CGKeyCode, shift: Bool)] = {
        var keys: [Character: (code: CGKeyCode, shift: Bool)] = [:]
        func add(_ character: Character, _ code: Int, shifted: Character? = nil) {
            keys[character] = (CGKeyCode(code), false)
            if let shifted { keys[shifted] = (CGKeyCode(code), true) }
        }
        for (index, scalar) in "abcdefghijklmnopqrstuvwxyz".utf8.enumerated() {
            let keyCodes = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
            let lower = Character(UnicodeScalar(scalar))
            let upper = Character(String(lower).uppercased())
            add(lower, keyCodes[index], shifted: upper)
        }
        let shiftedDigits: [(Character, Int, Character)] = [
            ("1", 18, "!"), ("2", 19, "@"), ("3", 20, "#"), ("4", 21, "$"), ("5", 23, "%"),
            ("6", 22, "^"), ("7", 26, "&"), ("8", 28, "*"), ("9", 25, "("), ("0", 29, ")"),
        ]
        for (digit, code, shifted) in shiftedDigits { add(digit, code, shifted: shifted) }
        let punctuation: [(Character, Int, Character?)] = [
            (" ", 49, nil), ("-", 27, "_"), ("=", 24, "+"), ("[", 33, "{"), ("]", 30, "}"),
            ("\\", 42, "|"), (";", 41, ":"), ("'", 39, "\""), (",", 43, "<"), (".", 47, ">"),
            ("/", 44, "?"), ("`", 50, "~"),
        ]
        for (character, code, shifted) in punctuation { add(character, code, shifted: shifted) }
        return keys
    }()

    private static let shiftFlags: CGEventFlags = [.maskShift, .init(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))]

    private static let modifierKeys: [(name: KeyChord.Modifier, code: Int, flags: CGEventFlags)] = [
        (.cmd, kVK_Command, [.maskCommand, .init(rawValue: UInt64(NX_DEVICELCMDKEYMASK))]),
        (.shift, kVK_Shift, shiftFlags),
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
