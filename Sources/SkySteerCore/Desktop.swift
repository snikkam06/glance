import Foundation
import CoreGraphics

public struct WindowInfo: Equatable, Sendable {
    public var id: Int
    public var app: String
    public var bounds: CGRect
    public var isOwn: Bool
    public var pid: Int32?
    public var isMenuBar: Bool

    public init(id: Int, app: String, bounds: CGRect, isOwn: Bool = false, pid: Int32? = nil,
                isMenuBar: Bool = false) {
        self.id = id
        self.app = app
        self.bounds = bounds
        self.isOwn = isOwn
        self.pid = pid
        self.isMenuBar = isMenuBar
    }
}

public struct Focus: Equatable, Sendable {
    public var app: String
    public var windowID: Int?
    public var element: String?
    public var isSecure: Bool?
    public var isOwn: Bool

    public init(app: String, windowID: Int?, element: String? = nil, isSecure: Bool? = nil, isOwn: Bool = false) {
        self.app = app
        self.windowID = windowID
        self.element = element
        self.isSecure = isSecure
        self.isOwn = isOwn
    }
}

public struct DesktopScene: Equatable, Sendable {
    public let windows: [WindowInfo]
    public let focus: Focus

    public init(windows: [WindowInfo], focus: Focus) {
        self.windows = windows
        self.focus = focus
    }
}

public struct Observation: Sendable {
    public let frame: Frame
    public let scene: DesktopScene

    public init(frame: Frame, scene: DesktopScene) {
        self.frame = frame
        self.scene = scene
    }
}

public enum InputAction: Equatable, Sendable {
    case click(CGPoint, count: Int)
    case rightClick(CGPoint)
    case move(CGPoint)
    case dragDown(CGPoint), dragMove(CGPoint), dragUp(CGPoint)
    case scroll(CGPoint, lines: Int)
    case key(KeyChord)
    case text(String)
}

public protocol InputSink: AnyObject, Sendable {
    func perform(_ action: InputAction) throws
}

/// A snapshot of the checked window, in global Quartz points.
package struct PointerDestination: Equatable, Sendable {
    package let pid: Int32
    package let window: Int
    package let origin: CGPoint
    /// Only for a checked foreground click or hover, never a drag or scroll.
    package var alignCursor = false

    package init(pid: Int32, window: Int, origin: CGPoint) {
        self.pid = pid
        self.window = window
        self.origin = origin
    }

    /// Only the AppKit hit test uses a lower-left origin. Quartz events
    /// already use global display points, including on Retina displays.
    package static func appKitPoint(_ point: CGPoint, primary: CGRect) -> CGPoint {
        CGPoint(x: point.x, y: primary.maxY - point.y)
    }
}

/// AppKit-local focus notifications. The gate pairs entry with release
/// even when the task is stopped from the input-monitor thread.
package struct ApplicationFocus: Sendable {
    package let enter: @Sendable () throws -> Void
    package let leave: @Sendable () -> Void

    package init(enter: @escaping @Sendable () throws -> Void, leave: @escaping @Sendable () -> Void) {
        (self.enter, self.leave) = (enter, leave)
    }
}

/// An already dispatched press. Only the gate may drain its matching releases.
package final class PendingRelease: Sendable {
    package let delay: Double
    package let send: @Sendable () -> Void

    package init(delay: Double, send: @escaping @Sendable () -> Void) {
        self.delay = delay
        self.send = send
    }
}

/// A device may construct its event pair before entering the critical section.
package protocol PreparedInputSink: InputSink {
    /// A scoped sink can only deliver to this process, including keyboard events.
    var applicationPID: Int32? { get }
    @MainActor func prepareFocus() throws -> ApplicationFocus?
    func prepare(_ action: InputAction, destination: PointerDestination?) throws -> @Sendable () throws -> Void
    func preparePress(_ action: InputAction, destination: PointerDestination?) throws
        -> (@Sendable () throws -> PendingRelease)?
    /// Throws unless the takeover monitor is listening, for actions that post no events of their own.
    func checkListening() throws
}

/// Position the desktop cursor along a curved approach.
package protocol SystemPointerSink: PreparedInputSink {
    var pointerLocation: CGPoint? { get }
    /// Move the desktop pointer and deliver a real mouseMoved event.
    func positionPointer(at point: CGPoint) throws
    /// Move the desktop pointer without dispatching hover events along native menus.
    func warpPointer(at point: CGPoint) throws
}

package extension SystemPointerSink {
    func warpPointer(at point: CGPoint) throws { try positionPointer(at: point) }
}

package extension PreparedInputSink {
    func preparePress(_ action: InputAction, destination: PointerDestination?) throws
        -> (@Sendable () throws -> PendingRelease)? { nil }
    var applicationPID: Int32? { nil }
    @MainActor func prepareFocus() throws -> ApplicationFocus? { nil }
}

public struct TurnRequest: Sendable {
    public let turn: Int
    public let instructions: [String]
    public let results: [String]
    public let observation: Observation

    public init(turn: Int, instructions: [String], results: [String], observation: Observation) {
        self.turn = turn
        self.instructions = instructions
        self.results = results
        self.observation = observation
    }
}

public protocol ModelClient: Sendable {
    func stream(_ request: TurnRequest) -> ModelStream
}

public enum ModelEvent: Sendable, Equatable {
    case delta(String), completed, truncated(String)
}

public struct ModelStream: Sendable {
    public let events: AsyncThrowingStream<ModelEvent, Error>
    public let cancel: @Sendable () -> Void

    public init(events: AsyncThrowingStream<ModelEvent, Error>, cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.cancel = cancel
    }
}
