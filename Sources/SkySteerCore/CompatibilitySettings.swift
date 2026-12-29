import Foundation

/// Settings for screen-capture privacy and paced, natural input timing.
///
/// The two behaviors are independent: hiding Glance from screen captures is useful in any
/// screen share, while paced input also uses the Mac pointer for foreground desktop clicks.
public enum CompatibilitySettings {
    /// Leave Glance's windows and menu-bar icon out of other apps' screen captures where macOS supports it.
    public static let screenCaptureKey = "hideFromScreenCapture"
    /// Type one grapheme at a time with human-like pauses and hold mouse clicks briefly.
    public static let inputTimingKey = "naturalInputTiming"
    /// Earlier builds stored the input-timing choice under this key. Kept for one-time migration.
    public static let previousInputTimingKey = "outlierInputTiming"
    public static let typingWPMKey = "typingWPM"
    public static let pointerSpeedKey = "pointerSpeedPercent"
    public static let pointerSpeedRange = 10.0...200.0
    public static let defaultPointerSpeed = 100.0

    public static func boundedPointerSpeed(_ percent: Double) -> Double {
        guard percent.isFinite else { return defaultPointerSpeed }
        return min(pointerSpeedRange.upperBound, max(pointerSpeedRange.lowerBound, percent))
    }

    public static var pointerSpeed: Double {
        boundedPointerSpeed(UserDefaults.standard.object(forKey: pointerSpeedKey) as? Double ?? defaultPointerSpeed)
    }

    /// Keep Glance's animated pointer off screen while Execute is running.
    public static let hideCursorDuringLiveSessionKey = "hideCursorDuringLiveSession"
    public static let typingRange = 30...240
    public static let defaultWPM = 100

    public static func boundedWPM(_ value: Int) -> Int {
        min(typingRange.upperBound, max(typingRange.lowerBound, value))
    }

    public static var typingWPM: Int {
        boundedWPM(UserDefaults.standard.object(forKey: typingWPMKey) as? Int ?? defaultWPM)
    }

    /// Earlier builds bundled both behaviors under one key. Kept for one-time migration.
    public static let legacyCompatibilityKey = "outlierCompatibility"

    public static var hidesFromScreenCapture: Bool {
        UserDefaults.standard.bool(forKey: screenCaptureKey)
    }

    public static var humanizesInput: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: inputTimingKey) == nil, defaults.object(forKey: previousInputTimingKey) != nil {
            return defaults.bool(forKey: previousInputTimingKey)
        }
        return defaults.bool(forKey: inputTimingKey)
    }

    public static var hideCursorDuringLiveSession: Bool {
        UserDefaults.standard.bool(forKey: hideCursorDuringLiveSessionKey)
    }

    public static func setHideCursorDuringLiveSession(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: hideCursorDuringLiveSessionKey)
    }

    public static func setHidesFromScreenCapture(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: screenCaptureKey)
    }

    public static func setHumanizesInput(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: inputTimingKey)
    }

    /// Moves earlier stored choices to the current keys: the previous input-timing key first,
    /// then an earlier bundled setting that covered both independent toggles.
    public static func migrateLegacyIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: previousInputTimingKey) != nil {
            if defaults.object(forKey: inputTimingKey) == nil {
                defaults.set(defaults.bool(forKey: previousInputTimingKey), forKey: inputTimingKey)
            }
            defaults.removeObject(forKey: previousInputTimingKey)
        }
        guard defaults.object(forKey: legacyCompatibilityKey) != nil else { return }
        let legacy = defaults.bool(forKey: legacyCompatibilityKey)
        if defaults.object(forKey: screenCaptureKey) == nil { defaults.set(legacy, forKey: screenCaptureKey) }
        if defaults.object(forKey: inputTimingKey) == nil { defaults.set(legacy, forKey: inputTimingKey) }
        defaults.removeObject(forKey: legacyCompatibilityKey)
    }
}
