import Foundation

public enum ServiceSpeed: String, CaseIterable, Sendable {
    case standard = "default", fast, ultrafast

    public var label: String { self == .standard ? "Standard" : rawValue.capitalized }

    public static let changed = Notification.Name("OpenVoiceCursor.reportedServiceTier")

    public static func reported(_ raw: String?) -> String {
        switch raw {
        case "default", "standard": return "Standard"
        case "priority", "fast": return "Fast"
        case "ultrafast": return "Ultrafast"
        case "flex": return "Flex"
        case "scale": return "Scale"
        default: return "Unreported"
        }
    }

    public static func publish(_ raw: String?) {
        NotificationCenter.default.post(name: changed, object: reported(raw))
    }

    public static let ultraModels = ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra"]
}
