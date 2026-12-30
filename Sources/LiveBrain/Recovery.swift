import Foundation
import Providers
import SkySteerCore

/// Lets a task go on by itself where it would otherwise wait for the user's Continue. Nothing here sends input: it only
/// decides whether the model gets another look, and what it is told. Stop, Esc, a question, a password field, a blocked
/// app and a lost monitor never come here.
struct Recovery {
    /// What the task ran into. Only the fixed `reason` is ever logged.
    enum Obstacle: Equatable {
        /// The model saw no way on.
        case stuck
        /// Nothing shows whether what was sent worked. The text is for the user, if it comes to that.
        case unverified(String)
        /// A planning or review step that led nowhere.
        case offTrack
        /// The same input again and again on the same screen.
        case repeating
        /// Return was withheld, because the text or the selection could not be confirmed.
        case unconfirmedText
        /// The pointer target kept changing.
        case movingTarget
        /// Several waits on a screen that stayed the same.
        case unchanged
        /// Keys were held back, because much of the screen kept changing.
        case restless
        /// Many replies in a row that sent nothing to the Mac.
        case onlyLooking
        /// Replies without a command that could run.
        case noCommand
        /// The model called the task done, but its last action was refused and nothing ran.
        case refused(Rejection)

        var reason: String {
            switch self {
            case .stuck: return Rejection.stuck.rawValue
            case .unverified: return "unverified"
            case .noCommand: return "no_command"
            case .refused(let reason): return reason.rawValue
            case .offTrack, .repeating, .unconfirmedText, .movingTarget, .unchanged, .restless, .onlyLooking:
                return Rejection.noProgress.rawValue
            }
        }

        /// For the capsule while the task goes on.
        var note: String {
            switch self {
            case .unverified: return "Checking what is left to do."
            case .unchanged: return "Waiting for the screen to change."
            default: return "Trying another way."
            }
        }
    }

    /// In a row without visible progress, and for one instruction altogether: a screen that keeps moving looks like progress.
    static let most = 3, mostUnverified = 1, mostPerTask = 10
    /// Failed requests in a row, and for one instruction.
    static let mostRetries = 5, mostRetriesPerTask = 15
    private static let retryDelays = [0.4, 1.5, 4, 8, 15], limitDelays = [2.0, 5, 10], longestDelay = 30.0

    private(set) var inARow = 0, total = 0, retries = 0
    private var allRetries = 0, unverified = 0, at = 0.0
    /// What the screen looked like at the latest attempts. Coming back to one of them is no progress.
    private var seen: [Look] = []
    /// Every screen on which the result was unclear since the last step.
    private var doubts: [(why: String, screen: Look)] = []

    /// Takes one attempt from the budget. False once it is used up.
    mutating func take(_ obstacle: Obstacle, on frame: LiveFrame, sent: Bool, at time: Double) -> Bool {
        guard inARow < Self.most, total < Self.mostPerTask else { return false }
        if case .unverified(let why) = obstacle {
            guard unverified < Self.mostUnverified else { return false }
            unverified += 1
            if sent { doubts.append((why, Look(frame))) }
        }
        (inARow, total, at) = (inARow + 1, total + 1, time)
        seen = Array((seen + [Look(frame)]).suffix(4))
        return true
    }

    /// Input sent since the last attempt led to a screen no attempt has started from, so the next obstacle is a new one.
    /// True when it was the case.
    mutating func progressed(to frame: LiveFrame, lastInput: Double?) -> Bool {
        guard inARow > 0, let lastInput, lastInput > at, !seen.contains(where: { $0.matches(frame) }) else { return false }
        (inARow, unverified) = (0, 0)
        return true
    }

    /// Why `done` cannot be taken at its word: the result was unclear, and the screen looks as it did then.
    func doubts(_ frame: LiveFrame) -> String? { doubts.contains { $0.screen.matches(frame) } ? doubts.last?.why : nil }

    /// Another step ran, so its result is what counts from now on.
    mutating func acted() { doubts = [] }

    /// Seconds to leave the screen alone before the next look, at most: a change ends it.
    var patience: Double { [0, 1.2, 4][min(max(inARow, 1), 3) - 1] }
    func patience(for obstacle: Obstacle) -> Double {
        switch obstacle {
        // A page that is still sending or loading usually shows its result within this time.
        case .unverified: return 2.5
        case .unchanged: return [6, 12, 20][min(max(inARow, 1), 3) - 1]
        default: return patience
        }
    }

    /// Seconds until a failed request is worth another try. Nil when only the user can fix it, or when the tries are used up.
    mutating func retry(after error: ProviderError) -> Double? {
        guard retries < Self.mostRetries, allRetries < Self.mostRetriesPerTask else { return nil }
        let delay: Double
        switch error {
        case .network, .streamEnded, .server: delay = Self.retryDelays[retries]
        // The time for these is already spent, or the server is not running.
        case .timeout where retries < 2, .unreachable where retries < 2: delay = Self.retryDelays[retries]
        case .rateLimited(let after) where retries < Self.limitDelays.count && after ?? 0 <= Self.longestDelay:
            delay = max(after ?? 0, Self.limitDelays[retries])
        // A reply that was cut off or garbled is usually whole the second time.
        case .invalidResponse where retries == 0: delay = Self.retryDelays[0]
        default: return nil
        }
        (retries, allRetries) = (retries + 1, allRetries + 1)
        return delay
    }

    mutating func answered() { retries = 0 }

    /// A limit that holds whatever route the model takes, so only the user can go on from it.
    static func isFinal(_ reason: Rejection?) -> Bool {
        reason.map { [.secureField, .blockedApp, .blockedKey, .listeningLost, .displayChanged].contains($0) } ?? false
    }

    /// What the model is told. Fixed text: a remark of the model may quote the screen, and that is never an instruction.
    func message(for obstacle: Obstacle, sent: Bool) -> String {
        let start: String
        switch obstacle {
        case .stuck: start = "You wrote finish stuck, but the user still wants this done and nobody is at the Mac to help."
        case .unverified where sent:
            return "The result could not be confirmed. Look at the new image. If it shows what was asked, write done. "
                + "What you sent may have worked, so never do it again, by any means. "
                + "Only if a separate step of the instruction is clearly still missing, do that step now. "
                + "If just the confirmation is missing, finish unverified is the right answer: say what was sent."
        case .unverified: start = "You ended before anything was done, but the user still wants this done."
        case .offTrack: start = "That planning or review step is over and nothing in it ran. Go on with ordinary commands."
        case .repeating:
            start = "The same input came again and again without visible progress, so the last one did not run. That route is closed."
        case .unconfirmedText:
            start = "Return was not pressed, because the text or the highlighted item could not be confirmed. The text may already be there: "
                + "do not type it again. Correct it if it is wrong, or click the exact visible button or result."
        case .movingTarget: start = "The target kept changing, so the last clicks did not run. Pick a control that rests, or another way to it."
        case .unchanged: start = "The screen still shows what it did before. If nothing on it is visibly busy, waiting will not help: do the next step now."
        case .restless: start = "Much of the screen kept changing, so the last keys were not pressed. Click the control you need, or wait until it rests."
        case .onlyLooking: start = "Your last replies sent nothing to the Mac. You have seen enough: do the next step now."
        case .noCommand: start = "Your last replies had no command that could run. Reply only with commands from the list, one per line."
        case .refused(let reason): start = "You wrote done, but nothing ran for this instruction. The last action was refused: \(reason.text) "
            + "If the image already shows what was asked, write done again."
        }
        return start + " Look at the new image and compare it with the instruction. Take a different route within the user's constraints, "
            + "including any limits on input methods. Never repeat a step that may already have had its effect. "
            + (inARow >= Self.most ? "This is the last try before the task ends. " : "")
            + "If only the user can supply what is missing, such as a sign-in, a code or a choice, use ask_user."
    }
}

/// Enough of a picture to tell whether the screen is the same later, without keeping the picture.
private struct Look {
    private let geometry: LiveGeometry, signature: [UInt8]
    init(_ frame: LiveFrame) { (geometry, signature) = (frame.geometry, frame.signature) }

    /// By the measure of `LiveFrame.differsMaterially`.
    func matches(_ frame: LiveFrame) -> Bool {
        geometry == frame.geometry && zip(signature, frame.signature).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) } < 6
    }
}

/// Input that may have worked although nothing showed it. While the model looks for what is left to do on its own, the
/// same input must not go out again: a second press of Send is a second message. In memory only, never logged.
struct UncertainInput {
    /// What input does, however it is written: Return, a line break in text and a click on Send can all send one message.
    private enum Effect {
        /// A second click on a wide button can land far from the first, so the control counts where it is known.
        case press(CGPoint, isRight: Bool, ElementRef?), drag(CGPoint, CGPoint), text(String), submit, space, keys(KeyChord)

        /// Empty for what only moves about, which may be repeated. Letting go of the mouse button must never be held back.
        static func all(of command: LiveCommand, control: ElementRef? = nil) -> [Effect] {
            switch command {
            case .click(let x, let y, let kind): return [.press(CGPoint(x: x, y: y), isRight: kind == .right, control)]
            case .hold(let x, let y): return [.press(CGPoint(x: x, y: y), isRight: false, control)]
            case .drag(let x, let y, let toX, let toY):
                let from = CGPoint(x: x, y: y), to = CGPoint(x: toX, y: toY)
                return [isNear(from, to) ? .press(from, isRight: false, control) : .drag(from, to)]
            case .type(let text):
                let words = text.filter { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
                let isSent = text.contains(where: \.isNewline)
                return (words.isEmpty ? isSent ? [] : [.space] : [.text(words)]) + (isSent ? [.submit] : [])
            case .key(let chord):
                if command.pressesReturn { return [.submit] }
                if chord.key == "space", chord.modifiers.isEmpty { return [.space] }
                return movesAbout(chord) ? [] : [.keys(chord)]
            default: return []
            }
        }

        private static func movesAbout(_ chord: KeyChord) -> Bool {
            if ["left", "right", "up", "down", "home", "end", "pageup", "pagedown", "tab", "escape"].contains(chord.key) { return true }
            let switches = ["bracketleft", "bracketright", "grave"].contains(chord.key)
            if chord.modifiers == [.cmd, .shift] { return switches }
            return chord.modifiers == [.cmd] && (switches || ["a", "c", "f", "g", "l", "equal", "minus", "plus"].contains(chord.key)
                                                 || chord.key.allSatisfy(\.isNumber))
        }

        /// A second look at the same button lands a few pixels away.
        private static func isNear(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 12 && abs(a.y - b.y) <= 12 }

        /// Can set off whatever is under the pointer or has the keyboard.
        var activates: Bool {
            switch self {
            case .press, .submit, .space: return true
            default: return false
            }
        }
        var hasPoint: Bool {
            switch self {
            case .press, .drag: return true
            default: return false
            }
        }
        var isSubmit: Bool { if case .submit = self { return true } else { return false } }
        /// Puts new text where the keyboard is, so what submits it is a step of its own.
        var writes: Bool {
            switch self {
            case .text: return true
            case .keys(let chord): return chord.key.count == 1 && (chord.modifiers.isSubset(of: [.shift]) || chord == KeyChord("cmd+v"))
            default: return false
            }
        }

        func isSame(as other: Effect) -> Bool {
            switch (self, other) {
            case (.press(let a, let isRight, let control), .press(let b, let wasRight, let other)):
                return isRight == wasRight && (Self.isNear(a, b) || control != nil && control == other)
            case (.drag(let a, let b), .drag(let c, let d)): return Self.isNear(a, c) && Self.isNear(b, d)
            case (.text(let a), .text(let b)): return a == b
            case (.keys(let a), .keys(let b)): return a == b
            default: return false
            }
        }
    }

    enum Verdict {
        case clear
        /// It may be the same step or the next one, so the model is asked once. If it writes it again, it runs.
        case ask
        case withheld
        /// Withheld again: the model finds no other way.
        case insisted
    }

    private struct Sent {
        let effect: Effect
        /// What the screen looked like to the model and right before the input. Closing a dialog can lead back to it.
        let screens: [Look]
    }

    private var recent: [Sent] = [], held: [Sent] = []
    /// The screens on which held input stays held: where the result was unclear, where the input for it was sent, and
    /// what came by itself until another step ran.
    private var looks: [Look] = []
    private var hasMovedOn = false, hasActed = false, hasWritten = false, hasAsked = false, refusals = 0

    var isHolding: Bool { !looks.isEmpty }

    /// What was set off since the last text. Whatever came before that text was for something else.
    private var open: ArraySlice<Sent> {
        hasWritten ? [] : held.suffix(from: held.lastIndex { $0.effect.writes }.map { $0 + 1 } ?? 0)
    }

    /// True when the command can have changed more than what is in view. `target` is what it clicked, if that is known.
    mutating func sent(_ command: LiveCommand, on frames: [LiveFrame], target: LiveTarget?) -> Bool {
        // A click into a field only moves the keyboard. What is typed there counts by itself.
        let effects = target?.isField == true ? [] : Effect.all(of: command, control: target?.control), screens = frames.map(Look.init)
        guard !effects.isEmpty else { return false }
        recent = Array((recent + effects.map { Sent(effect: $0, screens: screens) }).suffix(24))
        hasActed = true
        hasWritten = hasWritten || effects.contains(where: \.writes)
        return true
    }

    /// Called when a result stayed unclear on `frame`.
    mutating func hold(on frame: LiveFrame) {
        let earlier = hasActed ? [] : looks
        held = recent
        (hasMovedOn, hasActed, hasWritten, hasAsked, refusals) = (false, false, false, false, 0)
        looks = earlier + [Look(frame)] + open.flatMap(\.screens)
    }

    /// The model decides on `frame` next. A screen that changed by itself releases nothing, also not together with a
    /// later step that changed nothing.
    mutating func sees(_ frame: LiveFrame) {
        guard isHolding, !hasMovedOn, !looks.contains(where: { $0.matches(frame) }) else { return }
        looks = Array((looks + [Look(frame)]).suffix(36))
    }

    /// The user looked and chose Continue, so the same step may be what they want. It is still remembered.
    mutating func release() { (held, looks) = ([], []) }

    /// The end of a turn. Once another step has run, the same command on a different screen is a step of its own. Looking
    /// around is no step.
    mutating func endTurn() { hasMovedOn = hasMovedOn || hasActed }

    /// Whether `command` has to stay unsent. `target` tells what a click is for. It is only asked while something is held.
    mutating func check(_ command: LiveCommand, on frame: LiveFrame, target: () -> LiveTarget?) -> Verdict {
        guard isHolding, !hasMovedOn || looks.contains(where: { $0.matches(frame) }),
              let first = Effect.all(of: command).first else { return .clear }
        var isHeld: Bool, mayBeNext = false
        switch first {
        case .submit, .space: isHeld = open.contains { $0.effect.activates }
        case .text: isHeld = held.contains { $0.effect.isSame(as: first) }
        case .press, .drag, .keys:
            let target = first.hasPoint ? target() : nil
            if target?.isField == true { return .clear }
            let effect = Effect.all(of: command, control: target?.control)[0]
            isHeld = held.contains { $0.effect.isSame(as: effect) }
            // Before the last text it was for something else, such as Add before the name of the item before.
            mayBeNext = !open.contains { $0.effect.isSame(as: effect) }
            // Send does what a Return may have done. Where Accessibility cannot tell, this may be Send.
            if !isHeld, !hasMovedOn, case .press(_, isRight: false, _) = effect, open.contains(where: { $0.effect.isSubmit }) {
                isHeld = target?.control != nil || target?.isKnown != true
            }
        }
        guard isHeld else { return .clear }
        if mayBeNext {
            if hasAsked { return .clear }
            hasAsked = true
            if refusals == 0 { return .ask }
        }
        refusals += 1
        return refusals > 1 ? .insisted : .withheld
    }
}

extension LiveTarget {
    /// The nearest thing here that takes a click. A hit inside a button often returns its text or icon.
    private var pressed: (element: ElementRef, isField: Bool)? {
        for element in lineage {
            if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(element.role) { return (element, true) }
            if ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTab"].contains(element.role) {
                return (element, false)
            }
        }
        return nil
    }
    /// The button or other control a click here sets off.
    var control: ElementRef? { pressed.flatMap { $0.isField ? nil : $0.element } }
    /// A click here only puts the keyboard into a text field.
    var isField: Bool { pressed?.isField == true }
}
