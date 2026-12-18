import CoreGraphics
import XCTest
@testable import LiveBrain

/// The screens a request that starts the context over shows besides the current one.
final class EarlierScreensTests: XCTestCase {
    private func screen(_ id: Int, _ shade: UInt8) -> LiveFrame { makeFrame(id: id, signature: [UInt8](repeating: shade, count: 2560)) }
    /// The same screen as `base` with one small part changed, such as a button or a moved game piece.
    private func nudged(_ id: Int, _ base: UInt8) -> LiveFrame {
        makeFrame(id: id, signature: [UInt8](repeating: base &+ 40, count: 100) + [UInt8](repeating: base, count: 2460))
    }

    func testQuickWorkOnOneScreenCarriesNothing() {
        var memory = EarlierScreens()
        for id in 1...30 { XCTAssertTrue(memory.see(id % 2 == 0 ? nudged(id, 50) : screen(id, 50), app: "com.example.game").isEmpty, "\(id)") }
    }

    func testAnotherAppsScreenAndAnotherPageOfThisAppAreShownOldestFirst() {
        var memory = EarlierScreens()
        _ = memory.see(screen(1, 40), app: "com.example.editor")       // the list, top
        _ = memory.see(screen(2, 80), app: "com.example.editor")       // the list, further down
        _ = memory.see(screen(3, 120), app: "com.example.browser")     // the site
        let shown = memory.see(screen(4, 160), app: "com.example.browser") // another page of the site
        XCTAssertEqual(shown.map(\.id), [1, 2, 3])
        XCTAssertEqual(shown.map(\.app), ["com.example.editor", "com.example.editor", "com.example.browser"])
    }

    func testTheCurrentScreenIsNeverShownAgainAndANewerLookReplacesAnOlderOne() {
        var memory = EarlierScreens()
        _ = memory.see(screen(1, 40), app: "com.example.editor")
        _ = memory.see(screen(2, 120), app: "com.example.browser")
        _ = memory.see(screen(3, 40), app: "com.example.editor")        // back on the list
        _ = memory.see(nudged(4, 40), app: "com.example.editor")        // a checkbox ticked on it
        let shown = memory.see(screen(5, 120), app: "com.example.browser")
        XCTAssertEqual(shown.map(\.id), [4], "the site itself is on screen; the list is shown as last seen")
    }

    func testCorrectionsKeepOnlyOneDistinctReferenceFromTheCurrentApp() {
        for app in ["com.example.editor", "com.example.other", nil] {
            var memory = EarlierScreens()
            _ = memory.see(screen(1, 40), app: "com.example.editor")
            _ = memory.see(screen(2, 80), app: "com.example.editor")
            _ = memory.see(screen(3, 120), app: "com.example.browser")
            memory.afterCorrection = true
            let shown = memory.see(screen(4, 160), app: app)
            XCTAssertEqual(shown.map(\.id), app == "com.example.editor" ? [2] : [])
            XCTAssertFalse(memory.see(screen(5, 160), app: app).contains { $0.id == 3 })
        }
    }

    func testAShownScreenIsTheJPEGThatWasUploaded() {
        let frame = makeFrame(id: 1, fill: 90, mark: CGRect(x: 20, y: 20, width: 120, height: 40))
        XCTAssertEqual(EarlierScreen(frame, app: nil).dataURL, frame.dataURL)
    }

    func testABlockedAppsScreenIsNeverShownAgain() {
        var memory = EarlierScreens()
        _ = memory.see(screen(1, 40), app: "com.example.editor")
        _ = memory.see(screen(2, 120), app: "com.apple.keychainaccess")
        let shown = memory.see(screen(3, 200), app: "com.example.browser")
        XCTAssertEqual(shown.map(\.id), [1])
    }

    func testTheRequestLabelsEarlierScreensAsNotCurrent() {
        let earlier = [EarlierScreen(makeFrame(id: 1), app: "com.example.editor")]
        let body = LiveAPI.body(options: LiveOptions(), history: [], words: nil, frame: makeFrame(id: 2), earlier: earlier)
        let input = body["input"] as? [[String: Any]] ?? []
        let content = input.first?["content"] as? [[String: Any]] ?? []
        XCTAssertEqual(content.compactMap { $0["type"] as? String }, ["input_text", "input_image"])
        XCTAssertEqual(content.first?["text"] as? String,
                       "Earlier screen 1 of 1, oldest first, with com.example.editor in front. Only to read: it is not the current screen.")
        let last = (input.last?["content"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertTrue(last?.hasPrefix("Current screen") == true, "the current screen comes last")
        XCTAssertEqual(LiveAPI.body(options: LiveOptions(), history: [], words: nil, frame: makeFrame(id: 2))["input"].map { ($0 as? [Any])?.count }, 1)
    }
}
