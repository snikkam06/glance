import Foundation
import XCTest
@testable import LiveBrain

final class PromptTests: XCTestCase {
    func testBenchmarkChangesOnlyInstructions() throws {
        var options = LiveOptions()
        options.liveMode = true
        let frame = makeFrame(id: 1)
        func body() -> [String: Any] {
            LiveAPI.body(options: options, history: [], words: nil, frame: frame)
        }
        var current = body()
        options.promptVariant = .original
        var prior = body()
        let v2 = try XCTUnwrap(current.removeValue(forKey: "instructions") as? String)
        options.promptVariant = .recovery
        let latest = try XCTUnwrap(body()["instructions"] as? String)
        let v1 = try XCTUnwrap(prior.removeValue(forKey: "instructions") as? String)
        XCTAssertEqual(current as NSDictionary, prior as NSDictionary)
        XCTAssertEqual(v2, LivePrompt.liveInstructions)
        XCTAssertTrue(latest.contains("refused before dispatch"))
        XCTAssertFalse(v2.contains("refused before dispatch"))
        XCTAssertLessThan(latest.utf8.count, v1.utf8.count)
        XCTAssertTrue(v2.contains("Never reuse stale coordinates"))
        XCTAssertTrue(v1.contains("act on the most likely reading"))
        XCTAssertEqual(v1.components(separatedBy: "Commands:\n").last, v2.components(separatedBy: "Commands:\n").last)
        XCTAssertLessThan(v2.utf8.count, v1.utf8.count)
        print("Live instructions bytes v1=\(v1.utf8.count) v2=\(v2.utf8.count) v3=\(latest.utf8.count)")
    }

    func testPreviewReplacesAllExecutionInstructions() {
        let preview = LivePrompt.compose(LivePrompt.liveInstructions, preview: true, probe: false,
                                         avatar: true, task: AdaptiveWork().instructions(allowFirstLaunch: true))
        XCTAssertTrue(preview.contains("no commands or coordinates"))
        for token in ["plan_task", "click_label", "visi FEELING"] {
            XCTAssertFalse(preview.contains(token))
        }
    }
}
