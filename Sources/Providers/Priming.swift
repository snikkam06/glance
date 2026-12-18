import Foundation
import SkySteerCore

/// Remembers, per host and model, that the server refused `service_tier`, so later requests skip it
/// instead of paying for a rejected round trip every turn.
package enum TierMemory {
    private static let lock = NSLock()
    private static var unsupported: Set<String> = []

    package static func key(host: String?, model: String, tier: String = "fast") -> String { "\(host ?? "")|\(model)|\(tier)" }

    package static func markUnsupported(_ key: String) {
        lock.lock()
        unsupported.insert(key)
        lock.unlock()
    }

    package static func isUnsupported(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return unsupported.contains(key)
    }

    package static func reset() {
        lock.lock()
        unsupported = []
        lock.unlock()
    }
}

/// Keeps priming to one request per host and model within `minInterval`.
package enum PrimeThrottle {
    private static let lock = NSLock()
    private static var last: [String: TimeInterval] = [:]

    package static func claim(_ key: String, minInterval: TimeInterval, now: TimeInterval = labNow()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let previous = last[key], now - previous < minInterval { return false }
        last[key] = now
        return true
    }
}
