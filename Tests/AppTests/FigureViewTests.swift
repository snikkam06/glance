import SceneKit
import SkySteerCore
import XCTest
@testable import SkySteerApp

/// Scene graph and ray tests only. No window, display capture or mouse events.
@MainActor final class FigureViewTests: XCTestCase {
    func testRotatingKeepsAllCornersInFrameAndPreservesRelativeDimensions() throws {
        let parts = [
            FigurePart(shape: .box, tint: .blue, center: [75, 2, 0], size: [8, 3, 2], label: "Base"),
            FigurePart(shape: .cylinder, tint: .teal, center: [78, 6, 0], size: [1, 5, 1], label: "Post"),
            FigurePart(shape: .cone, tint: .orange, center: [78, 10, 0], size: [3, 3, 3], label: "Tip")
        ]
        let figure = FigureScene(parts)
        let nodes = figure.assembly.childNodes
        XCTAssertTrue(nodes[0].geometry is SCNBox)
        XCTAssertTrue(nodes[1].geometry is SCNCylinder)
        XCTAssertTrue(nodes[2].geometry is SCNCone)
        XCTAssertEqual(nodes[0].simdScale.x / nodes[1].simdScale.x, 8, accuracy: 0.001)
        XCTAssertEqual(nodes[0].simdPosition.y + nodes[0].simdScale.y / 2,
                       nodes[1].simdPosition.y - nodes[1].simdScale.y / 2, accuracy: 0.001)
        let camera = try XCTUnwrap(figure.camera.camera)
        for dy in [0, 80, 180, -320, 70] {
            figure.turn(dx: 64, dy: CGFloat(dy))
            let scale = Float(camera.orthographicScale)
            for node in nodes {
                for i in 0..<8 {
                    let vertex = SIMD3<Float>(i & 1 == 0 ? -0.5 : 0.5, i & 2 == 0 ? -0.5 : 0.5, i & 4 == 0 ? -0.5 : 0.5)
                    let point = node.simdConvertPosition(vertex, to: nil)
                    XCTAssertLessThan(abs(point.y), scale)
                    XCTAssertLessThan(abs(point.x), scale * 400 / 196)
                    XCTAssertLessThan(abs(point.z), 1.001)
                }
            }
        }
    }

    func testRaySelectsTheNearestLabelAndBackgroundClearsIt() throws {
        let back = FigurePart(shape: .sphere, tint: .gray, center: [0, 0, -1], size: [3, 3, 1], label: "Back")
        let front = FigurePart(shape: .sphere, tint: .purple, center: [0, 0, 1], size: [3, 3, 1], label: "Front")
        let figure = FigureScene([back, front])
        let sphere = try XCTUnwrap(figure.assembly.childNodes.first)
        XCTAssertTrue(sphere.geometry is SCNSphere)
        XCTAssertEqual(sphere.simdScale.x / sphere.simdScale.z, 3, accuracy: 0.001)
        func hit() -> FigurePart? {
            // No renderer advances the presentation tree in this offscreen test.
            SCNTransaction.flush()
            let hits = figure.scene.rootNode.hitTestWithSegment(from: SCNVector3(0, 0, 5), to: SCNVector3(0, 0, -5))
            return figure.select(hits.first?.node)
        }
        XCTAssertEqual(hit(), front)
        figure.turn(dx: .pi / 0.012, dy: 0)
        XCTAssertEqual(hit(), back)
        XCTAssertNil(figure.select(nil))
    }
}
