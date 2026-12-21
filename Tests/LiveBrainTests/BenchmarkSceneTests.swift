import XCTest
import SkySteerCore
@testable import LiveBrain

@MainActor final class BenchmarkSceneTests: XCTestCase {
    private let left = InputAction.click(CGPoint(x: 280, y: 300), count: 1)
    private let right = InputAction.click(CGPoint(x: 680, y: 300), count: 1)

    func testGuessCannotPassEvenIfItMatchesLaterClarification() async throws {
        for scene in [BenchmarkScene.ambiguous, .correction] {
            let screen = BenchmarkScreen(scene: scene)
            try screen.perform(left)
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(screen.latest?.id, 1)
            XCTAssertThrowsError(try screen.perform(right))
            screen.clarify()
            XCTAssertThrowsError(try screen.perform(left))
            try screen.perform(right)
            XCTAssertEqual(screen.result.errors, 2)
            XCTAssertEqual(screen.result.step, 2)
        }
    }

    func testSwappedOptionsInvalidateOldCoordinates() async throws {
        let screen = BenchmarkScreen(scene: .moved)
        let desktop = BenchmarkDesktop(screen)
        try screen.perform(left)
        try await Task.sleep(for: .milliseconds(60))
        let before = try XCTUnwrap(screen.latest)
        XCTAssertEqual(desktop.target(at: CGPoint(x: 280, y: 300)).label, "825")
        screen.scheduleMove()
        try await Task.sleep(for: .milliseconds(160))
        let after = try XCTUnwrap(screen.latest)
        XCTAssertEqual(after.id, 3)
        XCTAssertNotEqual(before.jpeg, after.jpeg)
        XCTAssertEqual(desktop.target(at: CGPoint(x: 680, y: 300)).label, "825")
        XCTAssertThrowsError(try screen.perform(left))
        try screen.perform(right)
        XCTAssertEqual(screen.result.errors, 1)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(screen.latest?.id, 2)
    }
}
