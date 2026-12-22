/// A solid in an answer's local coordinate space. Y points up and Z toward
/// the viewer. Dimensions are full extents, including for ellipsoids.
public struct FigurePart: Equatable, Sendable {
    public enum Shape: String, CaseIterable, Sendable { case box, sphere, cylinder, cone }
    public enum Tint: String, CaseIterable, Sendable { case blue, teal, orange, red, purple, gray }
    public let shape: Shape
    public let tint: Tint
    public let center: SIMD3<Double>
    public let size: SIMD3<Double>
    public let label: String

    public init(shape: Shape, tint: Tint, center: SIMD3<Double>, size: SIMD3<Double>, label: String) {
        self.shape = shape
        self.tint = tint
        self.center = center
        self.size = size
        self.label = label
    }
}
