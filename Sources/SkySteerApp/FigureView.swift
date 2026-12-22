import SceneKit
import SkySteerCore
import SwiftUI

private extension FigurePart {
    var color: NSColor {
        switch tint {
        case .blue: return .systemBlue
        case .teal: return .systemTeal
        case .orange: return .systemOrange
        case .red: return .systemRed
        case .purple: return .systemPurple
        case .gray: return .lightGray
        }
    }

    func geometry() -> SCNGeometry {
        let solid: SCNGeometry
        switch shape {
        case .box: solid = SCNBox(width: 1, height: 1, length: 1, chamferRadius: 0.035)
        case .sphere: solid = SCNSphere(radius: 0.5)
        case .cylinder: solid = SCNCylinder(radius: 0.5, height: 1)
        case .cone: solid = SCNCone(topRadius: 0, bottomRadius: 0.5, height: 1)
        }
        let material = SCNMaterial()
        material.lightingModel = .blinn
        material.diffuse.contents = color
        material.specular.contents = NSColor(white: 0.42, alpha: 1)
        material.shininess = 0.45
        solid.materials = [material]
        return solid
    }
}

/// An orthographic illustration. Rotate the assembly, keeping the camera and lights fixed.
@MainActor final class FigureScene {
    let parts: [FigurePart]
    let scene = SCNScene()
    let camera = SCNNode()
    let assembly = SCNNode()
    private(set) var yaw: Float = -0.42
    private(set) var pitch: Float = 0.3

    init(_ parts: [FigurePart]) {
        self.parts = parts
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.simdPosition.z = 5
        scene.rootNode.addChildNode(camera)
        scene.rootNode.addChildNode(assembly)

        func light(_ type: SCNLight.LightType, at position: SIMD3<Float>, intensity: CGFloat) {
            let node = SCNNode()
            node.light = SCNLight()
            node.light?.type = type
            node.light?.intensity = intensity
            node.simdPosition = position
            node.simdLook(at: .zero)
            scene.rootNode.addChildNode(node)
        }
        light(.ambient, at: [0, 0, 1], intensity: 340)
        light(.directional, at: [-4, 6, 5], intensity: 940)
        light(.directional, at: [4, 2, -4], intensity: 720)

        guard let first = parts.first else { return }
        var low = first.center, high = first.center
        for part in parts {
            low = simd_min(low, part.center - part.size / 2)
            high = simd_max(high, part.center + part.size / 2)
        }
        // Normalize around the bounding box center so clipping planes work for any model units.
        let scale = 2 / simd_length(high - low)
        for part in parts {
            let node = SCNNode(geometry: part.geometry())
            node.simdPosition = SIMD3<Float>((part.center - (high + low) / 2) * scale)
            node.simdScale = SIMD3<Float>(part.size * scale)
            assembly.addChildNode(node)
        }
        turn(dx: 0, dy: 0)
    }

    func turn(dx: CGFloat, dy: CGFloat) {
        yaw += Float(dx) * 0.012
        pitch = min(.pi / 2, max(-.pi / 2, pitch - Float(dy) * 0.012))
        let rotation = simd_quatf(angle: pitch, axis: [1, 0, 0]) * simd_quatf(angle: yaw, axis: [0, 1, 0])
        assembly.simdOrientation = rotation

        // Fit the rotated boxes in the 400 × 196 viewport. Use the true projected
        // radius of an ellipsoid so a lone sphere fills the same space at any angle.
        var halfHeight: Float = 0.4
        for node in assembly.childNodes {
            let center = abs(rotation.act(node.simdPosition))
            func extent(_ axis: SIMD3<Float>) -> Float {
                let radii = abs(rotation.inverse.act(axis) * node.simdScale) / 2
                return node.geometry is SCNSphere ? simd_length(radii) : simd_reduce_add(radii)
            }
            halfHeight = max(halfHeight, center.y + extent([0, 1, 0]), (center.x + extent([1, 0, 0])) * 196 / 400)
        }
        camera.camera?.orthographicScale = Double(halfHeight) * 1.12
    }

    func select(_ hit: SCNNode?) -> FigurePart? {
        let nodes = assembly.childNodes
        let selected = nodes.firstIndex { $0 === hit }
        for (index, node) in nodes.enumerated() {
            let dim = selected != nil && index != selected
            node.geometry?.firstMaterial?.multiply.contents = NSColor(white: dim ? 0.55 : 1, alpha: 1)
        }
        return selected.map { parts[$0] }
    }
}

private struct FigureViewport: NSViewRepresentable {
    let parts: [FigurePart]
    @Binding var selected: FigurePart?

    final class Viewport: SCNView {
        var figure: FigureScene?
        var picked: ((FigurePart?) -> Void)?
        private var previous: CGPoint?
        private var dragged = false

        override var acceptsFirstResponder: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            previous = event.locationInWindow
            dragged = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let previous else { return }
            let point = event.locationInWindow
            let dx = point.x - previous.x, dy = point.y - previous.y
            guard dragged || hypot(dx, dy) > 3 else { return }
            dragged = true
            self.previous = point
            figure?.turn(dx: dx, dy: dy)
        }

        override func mouseUp(with event: NSEvent) {
            defer { previous = nil }
            guard previous != nil, !dragged else { return }
            let point = convert(event.locationInWindow, from: nil)
            picked?(figure?.select(hitTest(point, options: nil).first?.node))
        }
    }

    func makeNSView(context: Context) -> Viewport {
        let view = Viewport(frame: .zero)
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.rendersContinuously = false
        return view
    }

    func updateNSView(_ view: Viewport, context: Context) {
        view.picked = { selected = $0 }
        guard parts != view.figure?.parts else { return }
        let figure = FigureScene(parts)
        view.figure = figure
        view.scene = figure.scene
        view.pointOfView = figure.camera
    }

    static func dismantleNSView(_ view: Viewport, coordinator: ()) {
        view.picked = nil
        view.pointOfView = nil
        view.scene = nil
        view.figure = nil
    }
}

struct FigureView: View {
    let parts: [FigurePart]
    @State private var selected: FigurePart?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        VStack(spacing: 0) {
            FigureViewport(parts: parts, selected: $selected)
                .frame(width: 400, height: 196)
            HStack(spacing: 7) {
                if let selected {
                    Circle().fill(Color(nsColor: selected.color)).frame(width: 9, height: 9)
                    Text(verbatim: selected.label.isEmpty ? selected.shape.rawValue.capitalized : selected.label)
                } else {
                    Image(systemName: "rotate.3d")
                    Text("Drag to rotate · Click a part to see its label")
                }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .frame(width: 400, height: 36)
            .background(.black.opacity(0.24))
        }
        .background(RadialGradient(colors: [Color(red: 0.2, green: 0.26, blue: 0.38), Color(red: 0.07, green: 0.09, blue: 0.15)],
                                   center: .center, startRadius: 0, endRadius: 220))
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.16)))
        .onChange(of: parts) { selected = nil }
    }
}
