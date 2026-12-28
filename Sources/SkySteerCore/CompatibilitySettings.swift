import Foundation

/// Settings for working beside screenshots and input-monitoring tools such as Outlier.
///
/// The two behaviors are independent: hiding Glance from screen captures is useful in any
/// screen share, while natural input timing only changes how synthetic typing and clicks look.
public enum CompatibilitySettings {
    /// Leave Glance's windows and menu-bar icon out of other apps' screen captures where macOS supports it.
    public static let screenCaptureKey = "hideFromScreenCapture"
    /// Type one grapheme at a time with human-like pauses and hold mouse clicks briefly.
    public static let inputTimingKey = "outlierInputTiming"
    public static let typingWPMKey = "typingWPM"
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
    public static let legacyOutlierKey = "outlierCompatibility"

    public static var hidesFromScreenCapture: Bool {
        UserDefaults.standard.bool(forKey: screenCaptureKey)
    }

    public static var humanizesInput: Bool {
        UserDefaults.standard.bool(forKey: inputTimingKey)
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

    /// Moves an earlier bundled Outlier compatibility choice to both independent toggles.
    public static func migrateLegacyIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: legacyOutlierKey) != nil else { return }
        let legacy = defaults.bool(forKey: legacyOutlierKey)
        if defaults.object(forKey: screenCaptureKey) == nil { defaults.set(legacy, forKey: screenCaptureKey) }
        if defaults.object(forKey: inputTimingKey) == nil { defaults.set(legacy, forKey: inputTimingKey) }
        defaults.removeObject(forKey: legacyOutlierKey)
    }
}
