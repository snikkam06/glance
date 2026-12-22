import CoreImage
import CoreVideo
import Foundation

/// A region of the screen at the resolution it was captured in, for text too small to read in the 1280 image.
public struct FrameDetail: Sendable {
    public let jpeg: Data
    /// What was really cut, in pixels of the 1280 image: inside it, and grown to whole native pixels.
    public let region: CGRect
    /// Size of the cut picture.
    public let pixels: CGSize

    public var dataURL: String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

    /// Pixel of the cut picture to pixel of the 1280 image. Nil outside the picture.
    public func framePoint(_ x: Double, _ y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < pixels.width, y < pixels.height else { return nil }
        return CGPoint(x: region.minX + x * region.width / pixels.width,
                       y: region.minY + y * region.height / pixels.height)
    }
}

public enum DetailProblem: Error, Equatable {
    /// The region does not touch the image.
    case outside
    /// The region has no usable size.
    case empty
    /// The capture behind this frame was given back.
    case expired
    /// The frame never had a capture, or the picture could not be made.
    case unavailable
}

extension LiveFrame {
    /// Small read-only preview. Command coordinates are never inferred from an overview.
    func overview(longEdge: CGFloat = 768) -> LiveFrame {
        let size = geometry.pixels
        let ratio = longEdge / max(1, max(size.width, size.height))
        guard ratio > 0, ratio < 1, let image = CIImage(data: jpeg) else { return self }
        let pixels = CGSize(width: (size.width * ratio).rounded(), height: (size.height * ratio).rounded())
        guard let data = OriginalBuffer.context.screenJPEG(image.scaled(to: pixels), quality: 0.58),
              data.count < jpeg.count else { return self }
        return LiveFrame(id: id, jpeg: data, geometry: LiveGeometry(display: geometry.display, pixels: pixels,
                                                                 applicationPID: geometry.applicationPID),
                         capturedAt: capturedAt, signature: signature)
    }

    /// Cuts a region out of the original capture. Input is in pixels of the 1280 image, the coordinates the model uses.
    public func detail(x: Double, y: Double, width: Double, height: Double) throws -> FrameDetail {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { throw DetailProblem.empty }
        let image = geometry.pixels
        guard x < image.width, y < image.height, x + width > 0, y + height > 0 else { throw DetailProblem.outside }
        guard let original else { throw DetailProblem.unavailable }
        guard let buffer = original.buffer else { throw DetailProblem.expired }

        let native = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let scaleX = native.width / image.width, scaleY = native.height / image.height
        let (left, right) = Self.snap(x, x + width, scale: scaleX, limit: native.width)
        let (top, bottom) = Self.snap(y, y + height, scale: scaleY, limit: native.height)
        // Core Image counts y from the bottom.
        let cut = CGRect(x: left, y: native.height - bottom, width: right - left, height: bottom - top)
        let shrink = min(1, OriginalBuffer.longEdge / max(cut.width, cut.height))
        let size = CGSize(width: max(1, (cut.width * shrink).rounded()), height: max(1, (cut.height * shrink).rounded()))
        var picture = CIImage(cvPixelBuffer: buffer).cropped(to: cut)
        if size != cut.size { picture = picture.scaled(to: size) }
        // Finer than the 0.7 of the whole screen: this picture is asked for to read small text.
        guard let jpeg = OriginalBuffer.context.screenJPEG(picture, quality: 0.9) else { throw DetailProblem.unavailable }
        return FrameDetail(jpeg: jpeg, region: CGRect(x: left / scaleX, y: top / scaleY, width: cut.width / scaleX,
                                                      height: cut.height / scaleY), pixels: size)
    }

    /// Outwards to whole native pixels, inside the capture, and never less than one.
    private static func snap(_ from: Double, _ to: Double, scale: Double, limit: Double) -> (Double, Double) {
        let start = min(limit - 1, max(0, (from * scale).rounded(.down)))
        return (start, min(limit, max(start + 1, (to * scale).rounded(.up))))
    }
}

/// One native capture, held by reference and only in memory. It can be taken back while frames still point at it.
public final class OriginalBuffer: @unchecked Sendable {
    /// Longest side of a cut picture. Larger regions are scaled down to it.
    static let longEdge: CGFloat = 1600
    static let context = CIContext(options: [.cacheIntermediates: false])

    private let lock = NSLock()
    private var held: CVPixelBuffer?

    init(_ buffer: CVPixelBuffer) { held = buffer }

    var buffer: CVPixelBuffer? { lock.withLock { held } }
    func release() { lock.withLock { held = nil } }
}

/// Bounds how many captures stay alive, because ScreenCaptureKit stops delivering once all its buffers are held.
/// A frame nobody refers to frees its capture by itself, so at 30 frames a second the frame of a running request is not
/// pushed out by newer ones. Only when more than `limit` frames are in use does the oldest lose its capture.
final class OriginalStore: @unchecked Sendable {
    /// The newest frame, the one the running request saw, the one before a click, and the one being compared with it.
    static let limit = 4

    private struct Entry { weak var original: OriginalBuffer? }
    private let lock = NSLock()
    private var entries: [Entry] = []

    func add(_ original: OriginalBuffer) {
        lock.withLock {
            entries.removeAll { $0.original == nil }
            entries.append(Entry(original: original))
            while entries.count > Self.limit { entries.removeFirst().original?.release() }
        }
    }

    func releaseAll() {
        lock.withLock {
            entries.forEach { $0.original?.release() }
            entries = []
        }
    }
}

/// Turns a native capture into the frame the model sees. The scaling runs on the GPU; only the small image is copied.
final class FrameScaler: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    /// Scales the stored values as they are, so `pixels` stay in the display's own colors.
    private let plain = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    func frame(id: Int, from native: CVPixelBuffer, geometry: LiveGeometry, capturedAt: Double) -> LiveFrame? {
        guard let buffer = scaled(native, to: geometry.pixels),
              let jpeg = context.screenJPEG(CIImage(cvPixelBuffer: buffer), quality: 0.7) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { target in
            for row in 0..<height {
                memcpy(target.baseAddress! + row * width * 4, base + row * stride, width * 4)
            }
        }
        return LiveFrame(id: id, jpeg: jpeg, geometry: geometry, capturedAt: capturedAt,
                         signature: Signature.of(bgra: base, width: width, height: height, stride: stride),
                         pixels: pixels, width: width, height: height, original: OriginalBuffer(native))
    }

    private func scaled(_ native: CVPixelBuffer, to size: CGSize) -> CVPixelBuffer? {
        let width = Int(size.width), height = Int(size.height)
        if CVPixelBufferGetWidth(native) == width, CVPixelBufferGetHeight(native) == height { return native }
        var small: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &small)
        guard let small else { return nil }
        let image = CIImage(cvPixelBuffer: native, options: [.colorSpace: NSNull()]).scaled(to: size)
        plain.render(image, to: small, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
        // Carries the display's color space over, which the JPEG is converted from.
        CVBufferPropagateAttachments(native, small)
        return small
    }
}

private extension CIImage {
    /// Fills exactly `size` from the origin. The edge is extended first, or the outermost pixels would blend with nothing.
    func scaled(to size: CGSize) -> CIImage {
        let move = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
        return clampedToExtent().transformed(by: move, highQualityDownsample: true)
            .cropped(to: CGRect(origin: .zero, size: size))
    }
}

private extension CIContext {
    func screenJPEG(_ image: CIImage, quality: Double) -> Data? {
        jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                           options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality])
    }
}
