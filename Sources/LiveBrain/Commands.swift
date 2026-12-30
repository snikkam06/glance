import Foundation
import Providers
import SkySteerCore

/// The command set. Coordinates are pixels of the frame the model was shown.
public enum LiveCommand: Equatable, Sendable {
    public enum Click: String, Sendable, CaseIterable { case left, right, double }
    public enum Direction: String, Sendable, CaseIterable { case up, down }
    public enum Finish: String, Sendable, CaseIterable { case unverified, stuck }
    public enum Medium: String, Sendable, CaseIterable { case audio, video }
    case click(x: Double, y: Double, Click)
    case drag(x: Double, y: Double, toX: Double, toY: Double)
    case scroll(x: Double, y: Double, Direction, amount: Int)
    case type(String)
    case key(KeyChord)
    case openApp(String)
    case wait(ms: Int)
    case move(x: Double, y: Double)
    case hold(x: Double, y: Double)
    case release(x: Double, y: Double)
    case listApps
    /// Nil asks for the whole screen.
    case inspect(CGRect?)
    /// Has a question about what the Mac plays answered by a model that can hear. See `Hearing`.
    case listen(seconds: Int, Medium, question: String)
    case askUser(String)
    /// Kept for the rest of the task and sent with every request: earlier images are not.
    case note(String)
    /// Replaces every note, to make room.
    case rewriteNotes(String)
    /// Ends the task with a reply shown to the user, in a bubble next to the point it is about when there is one.
    case answer(String, at: CGPoint?)
    /// A display-only prefix to an answer. Both endpoints are in image pixels.
    case draw(ScreenMark.Kind, from: CGPoint, to: CGPoint, label: String, via: [CGPoint] = [])
    case figure([FigurePart])
    case done
    case finish(Finish, String)
    case cancelCurrentTask
}

public struct Step: Equatable, Sendable {
    public var name: String
    public var command: LiveCommand

    public init(name: String, command: LiveCommand) {
        self.name = name
        self.command = command
    }
}

/// `message` goes back to the model; only `code`, a fixed name, is ever logged.
public struct CommandError: Error, Equatable {
    public let message: String
    public var code = CommandError.badArguments

    public static let notACommand = "not_a_command"
    public static let badArguments = "bad_arguments"
    public static let tooLong = "too_long"
    public static let missingValue = "missing_value"
    public static let badNumber = "bad_number"
    public static let unsupportedValue = "unsupported_value"
    public static let unsupportedKey = "unsupported_key"
    public static let tooManyValues = "too_many_values"
    static let codes: Set<String> = [notACommand, badArguments, tooLong, missingValue, badNumber, unsupportedValue,
                                     unsupportedKey, tooManyValues]
}

/// Declares each command once: the text syntax and the parser both come from here.
struct CommandSpec {
    enum Kind { case number, word([String]), rest }
    struct Param { let name: String; let kind: Kind; let help: String; var optional = false }
    let name: String
    let help: String
    let params: [Param]

    static let all: [CommandSpec] = [
        .init(name: "click", help: "Click a point.", params: xy + [
            .init(name: "kind", kind: .word(["left", "right", "double"]), help: "Default left.", optional: true)]),
        .init(name: "drag", help: "Press at x y, release at to_x to_y.", params: xy + [
            .init(name: "to_x", kind: .number, help: "Image pixels."),
            .init(name: "to_y", kind: .number, help: "Image pixels.")]),
        .init(name: "scroll", help: "Scroll at a point.", params: xy + [
            .init(name: "direction", kind: .word(["up", "down"]), help: "Where the view moves."),
            .init(name: "amount", kind: .number, help: "Lines, not pixels: 1 to 30. Default 5.", optional: true)]),
        .init(name: "type", help: "Type text into the focused field. A line break presses Return. Use at most 900 characters per type line. Split longer passages across commands within the reply limit, preserving spaces exactly. Continue only the unsent remainder on the next turn.",
              params: [.init(name: "text", kind: .rest, help: "Exact text.")]),
        .init(name: "key", help: "Press one key or chord, such as return, cmd+a, shift+tab, cmd+comma, f5 or numpad1.",
              params: [.init(name: "keys", kind: .rest, help: "Joined with +.")]),
        .init(name: "open_app", help: "Open an app or bring it to the front.",
              params: [.init(name: "name", kind: .rest, help: "App name.")]),
        .init(name: "wait", help: "Wait for the screen to change.",
              params: [.init(name: "ms", kind: .number, help: "Milliseconds, up to 5000.")]),
        .init(name: "move", help: "Move the pointer without clicking, for example to show a menu or tooltip.", params: xy),
        .init(name: "menu", help: "Open one visible menu level, then stop for a fresh image. Hover a submenu row to expand it.", params: xy + [
            .init(name: "kind", kind: .word(["click", "right", "hover"]), help: "Click, right-click or hover.")]),
        .init(name: "hold", help: "Press the mouse button and keep it down. Only move, wait and release may follow; it is let go "
              + "at the end of your reply at the latest. Use drag for a plain drag.", params: xy),
        .init(name: "release", help: "Let go of the held mouse button at a point.", params: xy),
        .init(name: "list_apps", help: "Get the names of the running apps. Last line of a reply.", params: []),
        .init(name: "inspect", help: "Get a new image of the screen, and with x y w h also that part of it in full resolution, "
              + "to read small text. Last line of a reply.", params: [
            .init(name: "x", kind: .number, help: "", optional: true), .init(name: "y", kind: .number, help: "", optional: true),
            .init(name: "w", kind: .number, help: "", optional: true), .init(name: "h", kind: .number, help: "", optional: true)]),
        .init(name: "note", help: "Remember what an image shows for later turns. Write it before you "
              + "scroll or move on from what you will need. Does not end the reply.", params: [.init(name: "text", kind: .rest, help: "")]),
        .init(name: "notes_rewrite", help: "Replace all your notes with a shorter version of them, when they are nearly full.",
              params: [.init(name: "text", kind: .rest, help: "")]),
        .init(name: "draw", help: "Annotate the screen without input. For ring or highlight give opposite corners. "
              + "For arrow or line give start and end. Optional label up to 48 characters. "
              + "To sketch a path, give 3–24 consecutive x y pairs instead, no label.", params: [
            .init(name: "shape", kind: .word(ScreenMark.Kind.allCases.filter { $0 != .point }.map(\.rawValue)), help: "")] + xy + [
            .init(name: "to_x", kind: .number, help: ""), .init(name: "to_y", kind: .number, help: ""),
            .init(name: "label", kind: .rest, help: "", optional: true)]),
        .init(name: "figure", help: "Rotatable 3D diagram. Give 1–16 parts separated by | on one line. "
              + "Each: shape color x y z width height depth label (1–48 chars). Y up, Z toward viewer, center ±100, sizes 0.01–200. "
              + "Shapes: " + FigurePart.Shape.allCases.map(\.rawValue).joined(separator: ",") + ". Colors: "
              + FigurePart.Tint.allCases.map(\.rawValue).joined(separator: ",") + ".",
              params: [.init(name: "parts", kind: .rest, help: "")]),
        .init(name: "answer", help: "End the task by showing the user your reply, such as a summary or the answer to a question, "
              + "in their language, in a bubble on the screen. x y: a point on what the reply is about, such as the article, "
              + "chart, message or setting, so the bubble appears next to it. Leave them out only when the reply is about "
              + "nothing on the screen. Last line of a reply.", params: [
            .init(name: "x", kind: .number, help: "", optional: true), .init(name: "y", kind: .number, help: "", optional: true),
            .init(name: "text", kind: .rest, help: "")]),
        .init(name: "ask_user", help: "Ask the user one short question, in their language, only when what to send or type is missing, or "
              + "when a wrong guess could not be taken back, such as sending, deleting, buying or sharing the wrong thing. "
              + "Last line of a reply.", params: [.init(name: "question", kind: .rest, help: "")]),
        .init(name: "done", help: "The image shows that the instruction is finished, or nothing needs doing.", params: []),
        .init(name: "finish", help: "End without success: unverified when everything was sent but the image does not show whether it "
              + "worked, stuck when you cannot go on.", params: [
            .init(name: "status", kind: .word(["unverified", "stuck"]), help: ""), .init(name: "remark", kind: .rest, help: "")]),
        .init(name: "cancel_current_task", help: "The user's newest words tell you to stop or drop the work you are doing for them. "
              + "It ends the task at once and nothing after it runs. Not for cancelling something inside an app, such as a Cancel "
              + "button, an order or a meeting: that is ordinary work. Not for words that only mention or quote stopping, or that "
              + "are text to type.", params: []),
        listen,
    ]
    /// Only offered to a task that has someone to ask, so it is not in the list every prompt carries.
    static let listen = CommandSpec(name: "listen", help: "Have a question answered about what this Mac plays. Last line of a reply.", params: [
        .init(name: "seconds", kind: .number, help: ""), .init(name: "kind", kind: .word(LiveCommand.Medium.allCases.map(\.rawValue)), help: ""),
        .init(name: "question", kind: .rest, help: "")])
    private static let xy = [Param(name: "x", kind: .number, help: "Image pixels from the left."),
                             Param(name: "y", kind: .number, help: "Image pixels from the top.")]

    var usage: String {
        ([name] + params.map { $0.optional ? "[\($0.name)]" : "<\($0.name)>" }).joined(separator: " ") + " - " + help
            + params.compactMap { param -> String? in
                if case .word(let words) = param.kind { return " \(param.name): " + words.joined(separator: "|") + "." }
                return nil
            }.joined()
    }
}

/// Key names the model may use, mapped to the names input events accept.
enum KeyNames {
    private static let aliases = [
        "command": "cmd", "meta": "cmd", "super": "cmd", "control": "ctrl", "option": "opt", "alt": "opt",
        "enter": "return", "esc": "escape", "backspace": "delete", "page_up": "pageup", "page_down": "pagedown",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right",
        "backtick": "grave", "forward_delete": "forwarddelete",
    ]

    static func chord(_ text: String) throws -> KeyChord {
        let trimmed = text.filter { !$0.isWhitespace }
        var parts = trimmed.split(separator: "+").map { part -> String in
            let name = part.lowercased()
            return aliases[name] ?? name
        }
        // "+" separates keys, so "cmd++" or a lone "+" means the plus key.
        if trimmed == "+" || trimmed.hasSuffix("++") { parts.append("plus") }
        guard Set(parts).count == parts.count, let chord = KeyChord(parts.joined(separator: "+")) else {
            throw CommandError(message: "key: cannot press \(text.prefix(30))", code: CommandError.unsupportedKey)
        }
        return chord
    }
}

extension Step {
    init(name: String, arguments: [String: Any]) throws {
        func number(_ key: String) throws -> Double {
            guard let value = (arguments[key] as? NSNumber)?.doubleValue, value.isFinite else {
                throw CommandError(message: "\(name): \(key) must be a number",
                                   code: arguments[key] == nil ? CommandError.missingValue : CommandError.badNumber)
            }
            return value
        }
        func text(_ key: String) throws -> String {
            guard let value = arguments[key] as? String, !value.isEmpty else {
                throw CommandError(message: "\(name): \(key) is missing", code: CommandError.missingValue)
            }
            return value
        }
        func word<T: RawRepresentable & CaseIterable>(_ key: String, default fallback: T? = nil) throws -> T
            where T.RawValue == String {
            if arguments[key] == nil, let fallback { return fallback }
            guard let value = T(rawValue: try text(key)) else {
                throw CommandError(message: "\(name): \(key) must be " + T.allCases.map(\.rawValue).joined(separator: " or "),
                                   code: CommandError.unsupportedValue)
            }
            return value
        }
        self.name = name
        switch name {
        case "click": command = .click(x: try number("x"), y: try number("y"), try word("kind", default: .left))
        case "drag": command = .drag(x: try number("x"), y: try number("y"), toX: try number("to_x"), toY: try number("to_y"))
        case "scroll":
            let amount = arguments["amount"] == nil ? 5 : try number("amount")
            command = .scroll(x: try number("x"), y: try number("y"), try word("direction"),
                              amount: Int(min(30, max(1, amount))))
        case "type": command = .type(try text("text"))
        case "key": command = .key(try KeyNames.chord(try text("keys")))
        case "open_app": command = .openApp(try text("name"))
        case "wait": command = .wait(ms: Int(min(5000, max(0, try number("ms")))))
        case "move": command = .move(x: try number("x"), y: try number("y"))
        case "menu":
            let x = try number("x"), y = try number("y")
            switch try text("kind") {
            case "click": command = .click(x: x, y: y, .left)
            case "right": command = .click(x: x, y: y, .right)
            case "hover": command = .move(x: x, y: y)
            default: throw CommandError(message: "menu: expected click, right or hover", code: CommandError.unsupportedValue)
            }
        case "hold": command = .hold(x: try number("x"), y: try number("y"))
        case "release": command = .release(x: try number("x"), y: try number("y"))
        case "list_apps": command = .listApps
        case "inspect":
            command = .inspect(arguments["x"] == nil ? nil : CGRect(x: try number("x"), y: try number("y"),
                                                                    width: try number("w"), height: try number("h")))
        case "listen":
            command = .listen(seconds: Int(min(Double(Hearing.maxSeconds), max(1, try number("seconds")))), try word("kind"),
                              question: try text("question"))
        case "ask_user": command = .askUser(try text("question"))
        case "note": command = .note(try text("text"))
        case "notes_rewrite": command = .rewriteNotes(try text("text"))
        case "draw":
            let shape: ScreenMark.Kind = try word("shape")
            let start = CGPoint(x: try number("x"), y: try number("y"))
            let end = CGPoint(x: try number("to_x"), y: try number("to_y"))
            let label = (arguments["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if shape == .path {
                let values = label.split(separator: " ")
                guard (2...44).contains(values.count), values.count.isMultiple(of: 2) else {
                    throw CommandError(message: "draw path: expected 3–24 coordinate pairs")
                }
                var via = [end]
                for i in stride(from: 0, to: values.count, by: 2) {
                    guard let x = Double(values[i]), let y = Double(values[i + 1]), x.isFinite, y.isFinite else {
                        throw CommandError(message: "draw path: invalid coordinate", code: CommandError.badNumber)
                    }
                    via.append(CGPoint(x: x, y: y))
                }
                guard via.contains(where: { $0 != start }) else { throw CommandError(message: "draw path: empty path") }
                command = .draw(.path, from: start, to: via.removeLast(), label: "", via: via)
                break
            }
            guard shape != .point, start != end,
                  (shape != .ring && shape != .highlight) || (start.x != end.x && start.y != end.y),
                  label.count <= 48, label.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw CommandError(message: "draw: use a valid shape, distinct endpoints and a label of at most 48 characters")
            }
            command = .draw(shape, from: start, to: end, label: label)
        case "figure":
            let parts = try text("parts").split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count <= 16 else { throw CommandError(message: "figure: too many parts", code: CommandError.tooManyValues) }
            command = .figure(try parts.map(Self.figurePart))
        case "answer":
            command = .answer(try text("text"), at: arguments["x"] == nil ? nil : CGPoint(x: try number("x"), y: try number("y")))
        case "done": command = .done
        case "finish": command = .finish(try word("status"), arguments["remark"] as? String ?? "")
        case "cancel_current_task": command = .cancelCurrentTask
        default: throw CommandError(message: "unknown command \(name)")
        }
    }

    private static func figurePart(_ value: Substring) throws -> FigurePart {
        let fields = value.split(separator: " ", maxSplits: 8)
        guard fields.count == 9, let shape = FigurePart.Shape(rawValue: String(fields[0])),
              let tint = FigurePart.Tint(rawValue: String(fields[1])) else {
            throw CommandError(message: "figure: expected shape color x y z width height depth label")
        }
        let numbers = fields[2...7].compactMap { Double($0) }
        let label = fields[8].trimmingCharacters(in: .whitespaces)
        guard numbers.count == 6, numbers.allSatisfy(\.isFinite),
              numbers.prefix(3).allSatisfy({ (-100...100).contains($0) }),
              numbers.suffix(3).allSatisfy({ (0.01...200).contains($0) }),
              !label.isEmpty, label.count <= 48, label.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CommandError(message: "figure: check position, size and label (1–48 characters)")
        }
        return FigurePart(shape: shape, tint: tint, center: SIMD3(numbers[0], numbers[1], numbers[2]),
                          size: SIMD3(numbers[3], numbers[4], numbers[5]), label: label)
    }

    /// Only expand literal text. Keep escape pairs together and never reinterpret
    /// a suffix as a command. Leave oversized replies intact for normal rejection
    /// if the complete passage would exceed this turn's remaining line budget.
    static func typingLines(_ raw: String, remaining: Int) -> [String] {
        guard remaining > 1, raw.hasPrefix("type "), raw.count > 2000,
              raw.count <= 5 + 900 * min(remaining, 6), !raw.contains(where: \.isNewline) else { return [raw] }
        var lines: [String] = [], chunk = "type ", length = 0
        var characters = raw.dropFirst(5).makeIterator()
        while let character = characters.next() {
            let escaped = character == "\\" ? characters.next() : nil
            let size = escaped == nil ? 1 : 2
            if length + size > 900 {
                lines.append(chunk)
                chunk = "type "
                length = 0
            }
            chunk.append(character)
            if let escaped { chunk.append(escaped) }
            length += size
        }
        lines.append(chunk)
        return lines.count <= min(remaining, 6) ? lines : [raw]
    }

    /// One line of compact text, e.g. `click 640 400 double`, `key return`, `type hello\n`.
    public init(line raw: String) throws {
        guard raw.count <= 2000 else {
            let message = raw.hasPrefix("type ") ? "This line did not run. Split the remaining text into type lines of at most 900 characters. Preserve spaces." : "line too long"
            throw CommandError(message: message, code: CommandError.tooLong)
        }
        let line = Self.normalize(raw)
        let name = String(line.prefix { $0 != " " })
        guard let spec = CommandSpec.all.first(where: { $0.name == name }) else {
            throw CommandError(message: "not a command, ignored: \(name.prefix(20))", code: CommandError.notACommand)
        }
        let rest = line.dropFirst(name.count + 1)
        var arguments: [String: Any] = [:]
        if name == "answer" {
            // A point is optional, so the reply may start right away, even with a number.
            let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            let clean = { (text: Substring) in Self.unescape(text.trimmingCharacters(in: .whitespaces)[...]) }
            if parts.count == 3, let x = Double(parts[0]), let y = Double(parts[1]) {
                arguments = ["x": x, "y": y, "text": clean(parts[2])]
            } else {
                arguments["text"] = clean(rest)
            }
        } else if let param = spec.params.first, case .rest = param.kind {
            // Typed text keeps its spaces; the rest may hold line breaks but not surrounding space.
            arguments[param.name] = name == "type" ? Self.unescape(rest)
                : Self.multiline.contains(name) ? Self.unescape(rest.trimmingCharacters(in: .whitespaces)[...])
                : rest.trimmingCharacters(in: .whitespaces)
        } else {
            var limit = Int.max
            if case .rest = spec.params.last?.kind { limit = spec.params.count - 1 }
            let words = rest.split(separator: " ", maxSplits: limit, omittingEmptySubsequences: true).map(String.init)
            // done may carry a trailing remark; every other command must match its syntax exactly.
            guard words.count <= spec.params.count || name == "done" else {
                throw CommandError(message: "\(name): too many values", code: CommandError.tooManyValues)
            }
            for (param, word) in zip(spec.params, words) {
                if case .number = param.kind { arguments[param.name] = Double(word) ?? Double.nan } else { arguments[param.name] = word }
            }
        }
        try self.init(name: name, arguments: arguments)
    }

    /// Parses one command line and converts its coordinates into pixels of `imageSize`.
    /// For `.pixels`, coordinates are kept as-is; for `.thousandths`, values outside 0–1000 or non-finite
    /// are rejected and `1000` maps to the last valid pixel.
    public init(line raw: String, coordinates: CoordinateSpace, imageSize: CGSize) throws {
        let parsed = try Step(line: raw)
        self = try parsed.scaled(from: coordinates, to: imageSize)
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    /// Converts all coordinates in this step from `space` into pixels of `imageSize`.
    public func scaled(from space: CoordinateSpace, to imageSize: CGSize) throws -> Step {
        guard space != .pixels else { return self }
        func point(_ x: Double, _ y: Double) throws -> (Double, Double) {
            guard let scaled = space.pointToPixels(x: x, y: y, imageSize: imageSize) else {
                throw CommandError(message: "\(name): coordinates must be between 0 and 1000", code: CommandError.badNumber)
            }
            return scaled
        }
        let converted: LiveCommand
        switch command {
        case .click(let x, let y, let kind):
            let (px, py) = try point(x, y)
            converted = .click(x: px, y: py, kind)
        case .drag(let x, let y, let toX, let toY):
            let (px, py) = try point(x, y)
            let (ptx, pty) = try point(toX, toY)
            converted = .drag(x: px, y: py, toX: ptx, toY: pty)
        case .scroll(let x, let y, let direction, let amount):
            let (px, py) = try point(x, y)
            converted = .scroll(x: px, y: py, direction, amount: amount)
        case .move(let x, let y):
            let (px, py) = try point(x, y)
            converted = .move(x: px, y: py)
        case .hold(let x, let y):
            let (px, py) = try point(x, y)
            converted = .hold(x: px, y: py)
        case .release(let x, let y):
            let (px, py) = try point(x, y)
            converted = .release(x: px, y: py)
        case .inspect(let rect?):
            guard let scaled = space.rectToPixels(rect, imageSize: imageSize) else {
                throw CommandError(message: "\(name): region coordinates must be between 0 and 1000", code: CommandError.badNumber)
            }
            converted = .inspect(scaled)
        case .draw(let kind, let start, let end, let label, let via):
            let (x, y) = try point(start.x, start.y)
            let (toX, toY) = try point(end.x, end.y)
            let vertices = try via.map { vertex in
                let (px, py) = try point(vertex.x, vertex.y)
                return CGPoint(x: px, y: py)
            }
            converted = .draw(kind, from: CGPoint(x: x, y: y), to: CGPoint(x: toX, y: toY), label: label, via: vertices)
        case .answer(let text, let at?):
            // Two numbers outside the picture were the start of the reply, not a point.
            let point = space.pointToPixels(at, imageSize: imageSize)
            converted = .answer(point == nil ? "\(Self.number(at.x)) \(Self.number(at.y)) \(text)" : text, at: point)
        case .type, .key, .openApp, .wait, .listApps, .inspect(nil), .listen, .askUser, .note, .rewriteNotes, .figure, .answer(_, nil), .done, .finish, .cancelCurrentTask:
            converted = command
        }
        return Step(name: name, command: converted)
    }

    /// The scroll amount a line asked for, when it was more than a scroll can do.
    static func cappedScroll(in line: String) -> Double? {
        let words = normalize(line).split(separator: " ")
        guard words.first == "scroll", words.count >= 5, let asked = Double(words[4]), asked > 30 else { return nil }
        return asked
    }

    /// The command a rejected line began with, as a fixed name for the log. Nil when it named none.
    static func knownName(in raw: String) -> String? {
        let name = normalize(String(raw.prefix(200))).prefix { $0 != " " }
        return CommandSpec.all.first { $0.name == name }?.name
    }

    /// Prose or an item of a list. After a note this is more of the note, written with real line breaks.
    static func readsAsText(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        return knownName(in: line) == nil || listMarker.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static let multiline: Set<String> = ["note", "notes_rewrite"]

    private static let listMarker = try! NSRegularExpression(pattern: #"^(?:[-*\u2022]|\d{1,2}[.)])\s+"#)
    private static let pointerVerb = try! NSRegularExpression(pattern: #"^(?:click|drag|scroll|wait|move|menu|hold|release|inspect)\b"#)

    /// Strips harmless formatting models add around a command: list markers, wrapping backticks, and
    /// commas, parentheses or a final period around coordinates. Typed text is never changed.
    static func normalize(_ raw: String) -> String {
        // Only leading space goes: a trailing space can be part of typed text.
        var line = String(raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r")).drop { $0 == " " || $0 == "\t" })
        if line.count >= 2, line.hasPrefix("`"), line.hasSuffix("`"), !line.hasPrefix("```") {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let range = NSRange(line.startIndex..., in: line)
        if let match = listMarker.firstMatch(in: line, range: range), let found = Range(match.range, in: line) {
            line.removeSubrange(found)
        }
        let pointer = pointerVerb.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        if pointer {
            line = String(line.map { ",()".contains($0) ? " " : $0 })
        }
        if pointer || line.hasPrefix("key ") || line.hasPrefix("open_app ") {
            // A "." or ";" right after "+" or the verb is the key itself, as in key cmd+. or key ;
            while let last = line.last, ".;".contains(last),
                  !(line.hasPrefix("key ") && " +".contains(line.dropLast().last ?? " ")) { line.removeLast() }
            line = line.trimmingCharacters(in: .whitespaces)
        }
        return line
    }

    private static func unescape(_ text: Substring) -> String {
        var result = "", escaped = false
        for character in text {
            if escaped {
                result += character == "n" ? "\n" : character == "t" ? "\t" : character == "\\" ? "\\" : "\\\(character)"
                escaped = false
            } else if character == "\\" { escaped = true } else { result.append(character) }
        }
        return escaped ? result + "\\" : result
    }

    /// The verb shown in the status capsule and timing events.
    public var verb: String {
        switch command {
        case .click(_, _, let kind): return kind == .left ? "click" : kind == .double ? "double_click" : "right_click"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .type: return "type"
        case .key: return "key"
        case .openApp: return "open_app"
        case .wait: return "wait"
        case .done: return "done"
        case .move: return "move"
        case .hold, .release, .listApps, .inspect, .listen, .askUser, .note, .rewriteNotes, .draw, .figure, .answer, .finish, .cancelCurrentTask: return name
        }
    }

    var coordinates: [(Double, Double)] {
        switch command {
        case .click(let x, let y, _), .scroll(let x, let y, _, _), .move(let x, let y), .hold(let x, let y), .release(let x, let y): return [(x, y)]
        case .drag(let x, let y, let toX, let toY): return [(x, y), (toX, toY)]
        default: return []
        }
    }

    /// The command means a place in the image the model saw, also when it sends no input there.
    var hasPoint: Bool {
        switch command {
        case .inspect(let region): return region != nil
        case .draw: return true
        case .answer(_, let point): return point != nil
        default: return !coordinates.isEmpty
        }
    }
}

/// Turns streamed text pieces into complete lines. Works on scalars because "\r\n" is one Swift Character.
public struct LiveLineAssembler {
    private var buffer = String.UnicodeScalarView()

    public init() {}

    public mutating func push(_ piece: String) -> [String] {
        var lines: [String] = []
        for scalar in piece.unicodeScalars {
            if scalar == "\n" { lines += flush() } else { buffer.append(scalar) }
        }
        return lines
    }

    /// The last line may have no newline. Call only when the response completed normally.
    public mutating func flush() -> [String] {
        defer { buffer.removeAll() }
        let line = String(buffer)
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("```") ? [] : [line]
    }
}

/// Binds prompt, allowed commands, coordinate space, image budget, and turn rules for a provider.
public struct LiveProfile: Sendable, Equatable {
    public let instructions: String
    public let allowedCommands: Set<String>
    public let coordinates: CoordinateSpace
    /// Maximum images sent per turn (1 = current screenshot only).
    public let maxImages: Int
    public let maxCommandsPerTurn: Int
    /// When true, commands run only after the stream completes normally; error, truncation, or early EOF runs nothing.
    public let bufferUntilStreamEnds: Bool
    /// Default turn limit per task (`nil` = unlimited).
    public let defaultMaxTurns: Int?
    /// Whether `finish stuck` triggers effort-escalated pushbacks.
    public let pushesBackOnStuck: Bool
    /// When true, the request tells the task so far as one user turn, with no assistant turns and no coordinates.
    public let sendsTaskLog: Bool

    public static let openAI = LiveProfile(
        instructions: LivePrompt.instructions,
        allowedCommands: Set(CommandSpec.all.map(\.name)),
        coordinates: .pixels,
        maxImages: LiveSocket.maxPictures,
        maxCommandsPerTurn: 6,
        bufferUntilStreamEnds: false,
        defaultMaxTurns: nil,
        pushesBackOnStuck: true,
        sendsTaskLog: false
    )

    /// All that OpenAI has, in the coordinates Gemini answers with.
    public static let antigravity = LiveProfile(
        instructions: LivePrompt.scaled(LivePrompt.instructions),
        allowedCommands: openAI.allowedCommands,
        coordinates: .thousandths,
        maxImages: openAI.maxImages,
        maxCommandsPerTurn: openAI.maxCommandsPerTurn,
        bufferUntilStreamEnds: false,
        defaultMaxTurns: nil,
        pushesBackOnStuck: true,
        sendsTaskLog: false
    )

    /// The same as OpenAI: Claude points in pixels of the picture it was given.
    public static let claude = openAI

    public static let localCommands: Set<String> = [
        "click", "key", "type", "wait", "done", "finish", "ask_user", "cancel_current_task",
    ]

    public static func local(coordinates: CoordinateSpace = .standard) -> LiveProfile {
        LiveProfile(
            instructions: LivePrompt.localInstructions(coordinates: coordinates),
            allowedCommands: localCommands,
            coordinates: coordinates,
            maxImages: 1,
            maxCommandsPerTurn: 1,
            bufferUntilStreamEnds: true,
            defaultMaxTurns: 40,
            pushesBackOnStuck: false,
            sendsTaskLog: true
        )
    }

    public static func forProvider(_ provider: ModelProvider, coordinates: CoordinateSpace = .standard) -> LiveProfile {
        switch provider {
        case .openAI: return .openAI
        case .antigravity: return .antigravity
        case .claude, .claudeAPI: return .claude
        case .local: return .local(coordinates: coordinates)
        }
    }
}
