import Foundation

/// A screen the model has seen and that has since given way to a very different one. Keeps only the JPEG that was uploaded
/// for it and the signature to compare it with, never the capture it came from.
struct EarlierScreen: Sendable {
    let id: Int
    let jpeg: Data
    let signature: [UInt8]
    /// Bundle identifier of the app that was in front.
    let app: String?

    init(_ frame: LiveFrame, app: String?) {
        (id, jpeg, signature, self.app) = (frame.id, frame.jpeg, frame.signature, app)
    }

    /// The same bytes that went out with the request that first showed it.
    var dataURL: String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }
}

/// What the model has seen of the task's other screens, for a request that has to start the context over. A chained request
/// needs none of it: the server still holds those pictures. A screen on which only a small part changes, such as a button, a
/// list row or a game board, is one screen, so quick work on it never carries more than the current picture.
struct EarlierScreens {
    private var last: EarlierScreen?
    private var left: [EarlierScreen] = []
    /// The next request follows a change of instructions. Keep only the most recent
    /// distinct view of this app as a read-only reference to the original selection.
    var afterCorrection = false

    /// At most `fromOtherApps + fromThisApp` go with a request: with the current picture and an `inspect` part that is five.
    static let limit = 6, fromOtherApps = 2, fromThisApp = 1

    private static func isAnother(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) } >= Signature.columns * Signature.rows / 10
    }

    /// Takes the picture of the next request and returns the earlier ones worth showing with it, oldest first.
    /// A screen of a blocked app is never kept to be shown again.
    mutating func see(_ frame: LiveFrame, app: String?) -> [EarlierScreen] {
        if let last, last.app != app || Self.isAnother(frame.signature, last.signature) {
            // A newer look at the same screen replaces the older one.
            left.removeAll { $0.app == last.app && !Self.isAnother($0.signature, last.signature) }
            left = (left + [last]).suffix(Self.limit)
        }
        last = LiveHardLines.isBlocked(bundleID: app) ? nil : EarlierScreen(frame, app: app)
        if afterCorrection {
            afterCorrection = false
            left = left.last { app != nil && $0.app == app && Self.isAnother(frame.signature, $0.signature) }.map { [$0] } ?? []
            return left
        }
        let others = left.indices.filter { left[$0].app != app }.suffix(Self.fromOtherApps)
        let own = left.indices.filter { left[$0].app == app && Self.isAnother(frame.signature, left[$0].signature) }.suffix(Self.fromThisApp)
        return (others + own).sorted().map { left[$0] }
    }
}
