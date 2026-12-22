import Foundation

/// Ephemeral answer graphics in global, top-left display points. These never enter the input sink.
public struct ScreenMark: Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case point, ring, highlight, arrow, line, path
    }

    public let kind: Kind
    public let start: CGPoint
    public let end: CGPoint
    public let label: String
    public let via: [CGPoint]

    public init(kind: Kind, start: CGPoint, end: CGPoint, label: String = "", via: [CGPoint] = []) {
        self.kind = kind
        self.start = start
        self.end = end
        self.label = label
        self.via = via
    }

    public var target: CGPoint {
        switch kind {
        case .point, .arrow, .line, .path: return end
        case .ring, .highlight: return CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        }
    }
}
