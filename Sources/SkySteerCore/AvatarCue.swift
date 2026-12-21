/// Presentation metadata only. No arbitrary strings cross into the renderer.
public struct AvatarCue: Sendable, Equatable {
    public enum Expression: String, Sendable, CaseIterable {
        case calm, warm, curious, unsure, delighted, startled, angry, deflated, docile, disdainful, neutral
    }
    public enum Gesture: String, Sendable, CaseIterable {
        case upNod = "up-nod", hardNod = "hard-nod", softNod = "soft-nod", smallBeat = "small-beat"
        case eyeLead = "eye-lead", bodyLift = "body-lift", reverse, gap, hold, take, shake, tilt
        case lookAway = "look-away", glance, leanIn = "lean-in"
    }

    public let expression: Expression
    public let gesture: Gesture?

    public init?(_ line: String) {
        guard line.utf8.count <= 64, !line.contains(where: \.isNewline) else { return nil }
        let parts = line.split(separator: " ")
        guard (2...3).contains(parts.count), parts[0] == "visi",
              let expression = Expression(rawValue: String(parts[1])) else { return nil }
        self.expression = expression
        if parts.count == 3 {
            guard let gesture = Gesture(rawValue: String(parts[2])) else { return nil }
            self.gesture = gesture
        } else { gesture = nil }
    }
}
