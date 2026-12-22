import AppKit
import CoreGraphics

/// Controls an extended software display for one Execute session. The
/// CGVirtualDisplay classes are private and can be absent on a future OS.
/// Keep the runtime boundary here. Never fall back to the main display.
@MainActor package final class AppDisplay {
    let id: CGDirectDisplayID
    private let lifetime: Pipe
    private let owner: Process
    private static let request = "GLANCE_DISPLAY_OWNER"
    typealias Layout = [CGDirectDisplayID: CGRect]
    private var baseline: Layout = [:]
    private var arranged: Layout = [:]
    private var closed = false
    private static var removal: Task<Void, Never>?
    private static var closing: CGDirectDisplayID?

    private init(id: CGDirectDisplayID, owner: Process, lifetime: Pipe) {
        self.id = id
        self.owner = owner
        self.lifetime = lifetime
    }

    /// Some releases of macOS retain a display until its owner exits.
    /// A child of this same executable owns just the display. EOF also
    /// releases it when the menu-bar app quits unexpectedly.
    package static func runOwnerIfRequested() {
        guard let request = ProcessInfo.processInfo.environment[request] else { return }
        let dimensions = request.split(separator: "x", omittingEmptySubsequences: false)
        guard dimensions.count == 2, let width = UInt32(dimensions[0]), let height = UInt32(dimensions[1]),
              (1...16384).contains(width), (1...16384).contains(height),
              getppid() > 1, isatty(STDIN_FILENO) == 0,
              let display = create(size: CGSize(width: Int(width), height: Int(height))),
              let number = display.value(forKey: "displayID") as? NSNumber else { exit(1) }
        withExtendedLifetime(display) {
            let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
            input.setEventHandler { exit(0) }
            input.resume()
            FileHandle.standardOutput.write(Data("\(number.uint32Value)\n".utf8))
            withExtendedLifetime(input) { dispatchMain() }
        }
    }

    private static func launch(size: CGSize) async throws -> AppDisplay {
        guard let executable = Bundle.main.executableURL else { throw WorkspaceError.display }
        let owner = Process(), input = Pipe(), output = Pipe()
        owner.executableURL = executable
        // No inherited keys or model configuration. The only reply is a display ID.
        owner.environment = [request: "\(Int(size.width))x\(Int(size.height))"]
        owner.standardInput = input
        owner.standardOutput = output
        owner.standardError = FileHandle.nullDevice
        try owner.run()
        do {
            let reply = output.fileHandleForReading
            var fd = pollfd(fd: reply.fileDescriptor, events: Int16(POLLIN), revents: 0)
            for _ in 0..<150 {
                try Task.checkCancellation()
                if poll(&fd, 1, 0) > 0 {
                    guard let id = UInt32(String(decoding: reply.availableData, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)), id != 0 else { break }
                    return AppDisplay(id: id, owner: owner, lifetime: input)
                }
                guard owner.isRunning else { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw WorkspaceError.display
        } catch {
            try? input.fileHandleForWriting.close()
            throw error
        }
    }

    /// WindowServer can forget the layout of other monitors when a display
    /// disappears. Keep an exact snapshot from before adding our screen.
    /// Only repair a shift caused by detachment, never a user's rearrangement.
    func close(afterRepair: @escaping @MainActor () -> Void = {}) {
        guard !closed else { return }
        closed = true
        Self.closing = id
        let initial = baseline, primary = CGMainDisplayID()
        let unchanged = arranged == Self.online() && initial[primary]?.origin == .zero
        try? lifetime.fileHandleForWriting.close()
        Self.removal = Task { @MainActor [id] in
            defer { Self.removal = nil }
            for _ in 0..<50 where Self.online()[id] != nil {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard Self.online()[id] == nil else { return }
            Self.closing = nil
            guard unchanged else { return }
            let detached = Self.online()
            // WindowServer can re-home a window after the display vanishes,
            // even when all the other display origins stayed the same.
            try? await Task.sleep(for: .milliseconds(120))
            guard CGMainDisplayID() == primary, Self.online() == detached else { return }
            if detached == initial {
                afterRepair()
                return
            }
            let changes = Self.displaced(before: initial, after: detached, primary: primary)
            // Restore the pre-existing session layout even if the user
            // quits Glance next. Never write permanent display preferences.
            guard !changes.isEmpty,
                  initial.keys.allSatisfy({ CGDisplayIsInMirrorSet($0) == 0 && CGDisplayIsActive($0) != 0 }),
                  Self.place(changes, scope: .forSession) else { return }
            for _ in 0..<20 where Self.online() != initial {
                try? await Task.sleep(for: .milliseconds(40))
            }
            try? await Task.sleep(for: .milliseconds(120))
            if Self.online() == initial { afterRepair() }
        }
    }

    package static func finishRemoval() async { await removal?.value }
    package static var isRemoving: Bool { removal != nil }

    static func displaced(before: Layout, after: Layout, primary: CGDirectDisplayID) -> Layout {
        guard before[primary] != nil, before[primary] == after[primary], before.count == after.count,
              before.allSatisfy({ after[$0.key]?.size == $0.value.size }) else { return [:] }
        return before.filter { $0.value != after[$0.key] }
    }

    private static func place(_ layout: Layout, scope: CGConfigureOption) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        for (id, rect) in layout {
            guard let x = Int32(exactly: rect.minX), let y = Int32(exactly: rect.minY),
                  CGConfigureDisplayOrigin(config, id, x, y) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return CGCompleteDisplayConfiguration(config, scope) == .success
    }

    deinit { try? lifetime.fileHandleForWriting.close() }

    static func online() -> [CGDirectDisplayID: CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
    }

    /// Place the new screen corner-to-corner with the far right screen.
    /// No shared edge for the user's mouse to cross.
    static func origin(beside displays: [CGRect], size: CGSize) -> CGPoint? {
        guard let width = UInt32(exactly: size.width), let height = UInt32(exactly: size.height),
              (1...16384).contains(width), (1...16384).contains(height), let right = displays.map(\.maxX).max(),
              let top = displays.filter({ $0.maxX == right }).map(\.minY).min() else { return nil }
        return CGPoint(x: right, y: top - size.height)
    }

    static func open(size: CGSize) async throws -> AppDisplay {
        await finishRemoval()
        try Task.checkCancellation()
        if let prior = closing, online()[prior] != nil { throw WorkspaceError.busy }
        let primary = CGMainDisplayID()
        let previous = online()
        guard previous[primary] != nil, let corner = origin(beside: Array(previous.values), size: size) else {
            throw WorkspaceError.display
        }
        let screen = try await launch(size: size)
        defer { if screen.arranged.isEmpty { screen.close() } }
        let id = screen.id
        guard previous[id] == nil else { throw WorkspaceError.display }
        func intact() -> Bool {
            let online = online()
            return CGMainDisplayID() == primary && CGDisplayIsInMirrorSet(id) == 0 &&
                previous.allSatisfy { online[$0.key] == $0.value }
        }
        for _ in 0..<50 {
            if CGDisplayIsActive(id) != 0 && CGDisplayBounds(id).size == size { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard intact(), CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
              CGDisplayBounds(id).size == size else { throw WorkspaceError.display }
        let target = CGRect(origin: corner, size: size)
        if CGDisplayBounds(id) != target {
            // WindowServer snaps the requested single-point overlap to the corner.
            guard place([id: target.offsetBy(dx: 0, dy: 1)], scope: .forAppOnly) else { throw WorkspaceError.display }
        }
        for _ in 0..<25 {
            let bounds = CGDisplayBounds(id)
            if intact(), CGDisplayIsActive(id) != 0, bounds.size == size,
               bounds.minX == corner.x, abs(bounds.minY - corner.y) <= 1 {
                screen.baseline = previous
                screen.arranged = previous
                screen.arranged[id] = bounds
                return screen
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw WorkspaceError.display
    }

    private static func create(size: CGSize) -> NSObject? {
        // alloc returns an owned reference consumed by the initializer.
        typealias Factory = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>?
        func factory(_ cls: AnyClass, _ name: String) -> Unmanaged<NSObject>? {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(cls, selector) else { return nil }
            return unsafeBitCast(method_getImplementation(method), to: Factory.self)(cls, selector)
        }
        let modeInit = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let initDisplay = NSSelectorFromString("initWithDescriptor:")
        let apply = NSSelectorFromString("applySettings:")
        guard let width = UInt32(exactly: size.width), let height = UInt32(exactly: size.height),
              let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor"),
              let displayClass = NSClassFromString("CGVirtualDisplay"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings"),
              let modeClass = NSClassFromString("CGVirtualDisplayMode"),
              let descriptor = factory(descriptorClass, "new")?.takeRetainedValue(),
              let settings = factory(settingsClass, "new")?.takeRetainedValue(),
              let modeMethod = class_getInstanceMethod(modeClass, modeInit),
              let displayMethod = class_getInstanceMethod(displayClass, initDisplay),
              let applyMethod = class_getInstanceMethod(displayClass, apply),
              class_getInstanceMethod(displayClass, NSSelectorFromString("displayID")) != nil else { return nil }
        let attributes: [String: Any] = [
            "name": "Glance", "maxPixelsWide": width, "maxPixelsHigh": height,
            "sizeInMillimeters": NSValue(size: CGSize(width: size.width / 4, height: size.height / 4)),
            // Don't let WindowServer restore windows from a previous app's session.
            "vendorID": 0x474C, "productID": 0x4743, "serialNum": UInt32.random(in: 1...UInt32.max)
        ]
        for (key, value) in attributes {
            guard descriptor.responds(to: NSSelectorFromString("set" + key.prefix(1).uppercased() + key.dropFirst() + ":"))
            else { return nil }
            descriptor.setValue(value, forKey: key)
        }
        let queue = NSSelectorFromString("setDispatchQueue:")
        if descriptor.responds(to: queue) { descriptor.perform(queue, with: DispatchQueue.main) }
        else if descriptor.responds(to: NSSelectorFromString("setQueue:")) { descriptor.setValue(DispatchQueue.main, forKey: "queue") }
        else { return nil }

        typealias Mode = @convention(c) (UnsafeRawPointer, Selector, UInt, UInt, Double) -> Unmanaged<NSObject>?
        typealias Display = @convention(c) (UnsafeRawPointer, Selector, NSObject) -> Unmanaged<NSObject>?
        typealias Apply = @convention(c) (NSObject, Selector, NSObject) -> Bool
        let newMode = unsafeBitCast(method_getImplementation(modeMethod), to: Mode.self)
        let newDisplay = unsafeBitCast(method_getImplementation(displayMethod), to: Display.self)
        let configure = unsafeBitCast(method_getImplementation(applyMethod), to: Apply.self)
        guard settings.responds(to: NSSelectorFromString("setModes:")),
              let blank = factory(modeClass, "alloc"),
              let mode = newMode(blank.toOpaque(), modeInit, UInt(width), UInt(height), 60)?.takeRetainedValue() else { return nil }
        settings.setValue([mode], forKey: "modes")
        guard let object = factory(displayClass, "alloc"),
              let display = newDisplay(object.toOpaque(), initDisplay, descriptor)?.takeRetainedValue(),
              configure(display, apply, settings) else { return nil }
        return display
    }
}
