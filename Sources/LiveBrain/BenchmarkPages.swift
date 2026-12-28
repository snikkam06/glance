import AppKit
import CoreText
import Providers
import SkySteerCore

/// Benchmark tasks that go through several drawn pages of a 1280-wide screen, the size real captures are sent at.
/// Like the older scenes they exist only in memory, and any input that is not the next step of the task fails.
struct BenchmarkPage {
    enum Expected: Equatable {
        /// A click, or for `hover` also resting the pointer, on the item with this label.
        case click(String), hover(String)
        case text(String), key(String)
    }
    enum Look: Equatable { case button, menu, field, circle, square, triangle, heading, text }
    struct Item {
        let label: String, rect: CGRect
        var look = Look.button
        var color = NSColor(srgbRed: 0.1, green: 0.28, blue: 0.78, alpha: 1)
        /// What Accessibility says. Shapes have no name, as in many canvases.
        var role: String? {
            switch look {
            case .button: return "AXButton"
            case .menu: return "AXMenuItem"
            case .field: return "AXTextField"
            default: return nil
            }
        }
    }
    let items: [Item]
    /// Empty on the last page, which shows Complete. Any of them moves the task on.
    var expected: [Expected] = []
    /// The label of the field that has the keyboard.
    var focused: String?
    /// What that field holds.
    var value = ""

    static let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)

    static func pages(_ scene: BenchmarkScene) -> [BenchmarkPage]? {
        func button(_ label: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 150) -> Item {
            Item(label: label, rect: CGRect(x: x, y: y, width: width, height: 40))
        }
        func heading(_ label: String) -> Item { Item(label: label, rect: CGRect(x: 80, y: 90, width: 900, height: 40), look: .heading) }
        let complete = BenchmarkPage(items: [heading("Complete")])
        switch scene {
        case .visual:
            func shape(_ look: Look, _ color: NSColor, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat) -> Item {
                Item(label: "\(look) \(Int(x)) \(Int(y))", rect: CGRect(x: x, y: y, width: size, height: size), look: look, color: color)
            }
            let first = [shape(.triangle, .systemRed, 140, 200, 80), shape(.circle, .systemGreen, 420, 180, 80), shape(.square, .systemGreen, 760, 220, 80),
                         shape(.circle, .systemBlue, 200, 480, 80), shape(.triangle, .systemGreen, 560, 500, 80), shape(.square, .systemRed, 940, 460, 80)]
            let second = [shape(.circle, .systemBlue, 160, 240, 60), shape(.circle, .systemBlue, 480, 220, 90), shape(.circle, .systemBlue, 860, 260, 45),
                          shape(.square, .systemBlue, 300, 520, 150), shape(.circle, .systemBlue, 760, 480, 140)]
            return [BenchmarkPage(items: first, expected: [.click(first[4].label)]),
                    BenchmarkPage(items: second, expected: [.click(second[4].label)]), complete]
        case .menu:
            func row(_ label: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> Item {
                Item(label: label, rect: CGRect(x: x, y: y, width: width, height: 28), look: .menu)
            }
            let bar = [row("File", 20, 4, 50), row("Edit", 74, 4, 50), row("View", 128, 4, 54), row("Window", 186, 4, 76)]
            let list = ["New", "Open…", "Export ▸", "Print…", "Close"].enumerated().map { row($1, 20, 34 + CGFloat($0) * 28, 180) }
            let formats = ["PNG", "PDF", "SVG"].enumerated().map { row($1, 202, 90 + CGFloat($0) * 28, 120) }
            return [BenchmarkPage(items: bar, expected: [.click("File")]),
                    BenchmarkPage(items: bar + list, expected: [.click("Export ▸"), .hover("Export ▸")]),
                    BenchmarkPage(items: bar + list + formats, expected: [.click("PDF")]), complete]
        case .form:
            let field = Item(label: "Project name", rect: CGRect(x: 80, y: 220, width: 420, height: 40), look: .field)
            let items = [heading("New project"), Item(label: "Project name", rect: CGRect(x: 80, y: 180, width: 300, height: 30), look: .text),
                         field, button("Cancel", 80, 320), button("Create", 250, 320)]
            return [BenchmarkPage(items: items, expected: [.click(field.label)]),
                    BenchmarkPage(items: items, expected: [.text("Harbor 27")], focused: field.label),
                    BenchmarkPage(items: items, expected: [.click("Create")], focused: field.label, value: "Harbor 27"), complete]
        case .browser:
            let address = Item(label: "Address", rect: CGRect(x: 260, y: 10, width: 700, height: 34), look: .field)
            func page(_ title: String) -> [Item] { [button("Back", 20, 8, 80), button("Share", 1100, 8, 90), address, heading(title)] }
            return [BenchmarkPage(items: page("Example home"), expected: [.key("cmd+l"), .click("Address")], value: "example.org"),
                    BenchmarkPage(items: page("Example home"), expected: [.text("harbor.example")], focused: "Address"),
                    BenchmarkPage(items: page("Example home"), expected: [.key("return")], focused: "Address", value: "harbor.example"),
                    BenchmarkPage(items: page("Complete"), value: "harbor.example")]
        case .long:
            // Every page has to be read before the next click, so nothing can be sent ahead.
            let names = ["Birch", "Maple", "Aspen", "Rowan"], wanted = [2, 0, 3, 1, 1, 3, 0, 2]
            return wanted.enumerated().map { page, target in
                let places: [(CGFloat, CGFloat)] = [(120, 260), (520, 260), (120, 520), (520, 520)]
                let items = names.indices.map { slot -> Item in
                    let place = places[(slot * 3 + page) % 4]
                    return button(names[slot], place.0, place.1)
                }
                return BenchmarkPage(items: [heading("Screen \(page + 1) of \(wanted.count): press \(names[target])")] + items,
                                     expected: [.click(names[target])])
            } + [complete]
        default: return nil
        }
    }

    func item(at point: CGPoint) -> Item? { items.last { $0.look != .heading && $0.look != .text && $0.rect.contains(point) } }

    /// The step that `action` completes. `typed` is what has already arrived of a text sent in pieces.
    func accepts(_ action: InputAction, typed: String) -> (moves: Bool, typed: String)? {
        for step in expected {
            switch (step, action) {
            case (.click(let label), .click(let point, 1)) where item(at: point)?.label == label: return (true, "")
            case (.hover(let label), .move(let point)) where item(at: point)?.label == label: return (true, "")
            case (.key(let name), .key(let chord)) where chord.description == name: return (true, "")
            case (.text(let whole), .text(let piece)) where whole.hasPrefix(typed + piece): return (typed + piece == whole, typed + piece)
            default: continue
            }
        }
        // Moving the pointer, selecting the text of a field and clicking the field that has the keyboard change nothing.
        switch action {
        case .move: return (false, typed)
        case .key(let chord) where chord.description == "cmd+a" && focused != nil: return (false, typed)
        case .click(let point, _) where focused != nil && item(at: point)?.label == focused: return (false, typed)
        default: return nil
        }
    }

    func draw(in ctx: CGContext) {
        let height = Self.bounds.height
        func write(_ text: String, _ size: CGFloat, _ color: NSColor, at origin: CGPoint, centered width: CGFloat? = nil) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: size > 20 ? .semibold : .regular), .foregroundColor: color]))
            let inset = width.map { ($0 - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2 } ?? 0
            ctx.textPosition = CGPoint(x: origin.x + inset, y: height - origin.y)
            CTLineDraw(line, ctx)
        }
        // A sidebar of small text, so the picture weighs about as much as one of a real app.
        for row in 0..<40 {
            write("Reference item \(row + 1), last opened on day \(row % 28 + 1)", 11, .darkGray, at: CGPoint(x: 985, y: 80 + CGFloat(row) * 17))
        }
        for item in items {
            let rect = CGRect(x: item.rect.minX, y: height - item.rect.maxY, width: item.rect.width, height: item.rect.height)
            let baseline = CGPoint(x: item.rect.minX, y: item.rect.midY + 5)
            ctx.setFillColor(item.color.cgColor)
            switch item.look {
            case .heading: write(item.label, 28, .black, at: CGPoint(x: item.rect.minX, y: item.rect.midY + 10))
            case .text: write(item.label, 14, .black, at: baseline)
            case .menu:
                ctx.setFillColor(CGColor(gray: 0.9, alpha: 1))
                ctx.fill(rect)
                write(item.label, 14, .black, at: CGPoint(x: baseline.x + 10, y: baseline.y))
            case .button:
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 7, cornerHeight: 7, transform: nil))
                ctx.fillPath()
                write(item.label, 15, .white, at: baseline, centered: item.rect.width)
            case .field:
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(rect)
                ctx.setStrokeColor(focused == item.label ? CGColor(red: 0.1, green: 0.4, blue: 1, alpha: 1) : CGColor(gray: 0.6, alpha: 1))
                ctx.setLineWidth(focused == item.label ? 3 : 1)
                ctx.stroke(rect)
                if !value.isEmpty { write(value, 15, .black, at: CGPoint(x: baseline.x + 10, y: baseline.y)) }
            case .circle: ctx.fillEllipse(in: rect)
            case .square: ctx.fill(rect)
            case .triangle:
                ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
                ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                ctx.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                ctx.fillPath()
            }
        }
    }
}
