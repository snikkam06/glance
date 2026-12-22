import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import XCTest
@testable import LiveBrain

/// Cuts from synthetic captures. No display is read.
final class DetailTests: XCTestCase {
    private static let red: [UInt8] = [0, 0, 255, 255], green: [UInt8] = [0, 255, 0, 255], blue: [UInt8] = [255, 0, 0, 255]
    private static let white: [UInt8] = [255, 255, 255, 255], black: [UInt8] = [0, 0, 0, 255]

    // MARK: What the cut shows

    func testOneNativePixelLinesVanishAt1280ButSurviveInTheDetail() throws {
        let lines = CGRect(x: 800, y: 400, width: 200, height: 100)
        let frame = try frame(capture(2560, 1600) { x, y in
            lines.contains(CGPoint(x: x, y: y)) && x % 2 == 0 ? Self.black : Self.white
        })
        let small = (410..<490).map { Int(frame.pixels[(225 * frame.width + $0) * 4]) }
        XCTAssertLessThan(small.max()! - small.min()!, 40, "The lines blend into one gray in the 1280 image")

        let detail = try frame.detail(x: 400, y: 200, width: 100, height: 50)
        XCTAssertEqual(detail.pixels, CGSize(width: 200, height: 100))
        let picture = try Picture(detail.jpeg)
        for x in 20..<180 {
            let value = picture.at(x, 50).green
            if x % 2 == 0 { XCTAssertLessThan(value, 70) } else { XCTAssertGreaterThan(value, 185) }
        }
    }

    func testTopIsTopAndLeftIsLeftInBothPictures() throws {
        let frame = try frame(capture(2560, 1600) { x, y in
            y < 100 ? (x < 100 ? Self.red : Self.white) : y >= 1500 ? (x >= 2460 ? Self.blue : Self.green) : Self.black
        })
        let whole = try Picture(frame.jpeg)
        XCTAssertEqual(whole.at(10, 10).name, "red")
        XCTAssertEqual(whole.at(1270, 790).name, "blue")
        XCTAssertEqual(Array(frame.pixels[0..<4]), Self.red, "The edge must not blend with nothing")
        XCTAssertEqual(Array(frame.pixels.suffix(4)), Self.blue)

        XCTAssertEqual(try Picture(frame.detail(x: 0, y: 0, width: 40, height: 40).jpeg).at(40, 40).name, "red")
        XCTAssertEqual(try Picture(frame.detail(x: 0, y: 760, width: 40, height: 40).jpeg).at(40, 40).name, "green")
        XCTAssertEqual(try Picture(frame.detail(x: 1240, y: 760, width: 40, height: 40).jpeg).at(40, 40).name, "blue")
    }

    func testALargeRegionIsScaledDownAndASmallOneIsNeverEnlarged() throws {
        let frame = try frame(capture(3840, 2400) { x, _ in x < 1920 ? Self.red : Self.blue })
        let whole = try frame.detail(x: 0, y: 0, width: 1280, height: 800)
        XCTAssertEqual(whole.pixels, CGSize(width: 1600, height: 1000))
        XCTAssertEqual(whole.region, CGRect(x: 0, y: 0, width: 1280, height: 800))
        let picture = try Picture(whole.jpeg)
        XCTAssertEqual([picture.width, picture.height], [1600, 1000])
        XCTAssertEqual(picture.at(780, 500).name, "red")
        XCTAssertEqual(picture.at(820, 500).name, "blue")

        XCTAssertEqual(try frame.detail(x: 10, y: 10, width: 4, height: 2).pixels, CGSize(width: 12, height: 6))
        XCTAssertEqual(try frame.detail(x: 10, y: 10, width: 1e-12, height: 1e-12).pixels, CGSize(width: 1, height: 1))
    }

    // MARK: Regions

    func testARegionThatPartlyLeavesTheImageIsClamped() throws {
        let frame = try frame(capture(2560, 1600) { _, _ in Self.white })
        XCTAssertEqual(try frame.detail(x: -50, y: -20, width: 100, height: 60).region, CGRect(x: 0, y: 0, width: 50, height: 40))
        XCTAssertEqual(try frame.detail(x: 1200, y: 780, width: 500, height: 500).region,
                       CGRect(x: 1200, y: 780, width: 80, height: 20))
        let grown = try frame.detail(x: 10.3, y: 10.6, width: 1, height: 1)
        XCTAssertEqual(grown.region, CGRect(x: 10, y: 10.5, width: 1.5, height: 1.5), "Grown to whole native pixels")
        XCTAssertEqual(grown.pixels, CGSize(width: 3, height: 3))
    }

    func testUnusableRegionsAreRefused() throws {
        let frame = try frame(capture(2560, 1600) { _, _ in Self.white })
        for (x, y) in [(1280.0, 0.0), (0, 800), (-10, 0), (0, -10), (5000, 5000)] {
            assertProblem(.outside) { try frame.detail(x: x, y: y, width: 10, height: 10) }
        }
        for (width, height) in [(0.0, 10.0), (10, 0), (-5, 10), (10, -5), (.nan, 10), (10, .infinity)] {
            assertProblem(.empty) { try frame.detail(x: 10, y: 10, width: width, height: height) }
        }
        assertProblem(.empty) { try frame.detail(x: .nan, y: 10, width: 10, height: 10) }
        assertProblem(.empty) { try frame.detail(x: 10, y: -.infinity, width: 10, height: 10) }
        assertProblem(.unavailable) { try makeFrame(id: 1).detail(x: 10, y: 10, width: 10, height: 10) }
    }

    func testAMarkFoundInTheDetailMapsBackToItsPlaceInTheImage() throws {
        // Scales 1, 1.5, 2 and 3, then native sizes whose ratio is uneven and differs between the axes.
        for (width, height) in [(1280, 800), (1920, 1200), (2560, 1600), (3840, 2400), (3024, 1964), (3456, 2234), (1366, 768)] {
            let mark = CGRect(x: width * 2 / 3, y: height / 5, width: 12, height: 12)
            let frame = try frame(capture(width, height) { x, y in
                mark.contains(CGPoint(x: x, y: y)) ? Self.white : Self.black
            })
            let scaleX = CGFloat(width) / frame.geometry.pixels.width, scaleY = CGFloat(height) / frame.geometry.pixels.height
            let middle = CGPoint(x: mark.midX / scaleX, y: mark.midY / scaleY)
            // The second region is large enough to be scaled down on the bigger captures.
            for region in [CGRect(x: middle.x - 41.3, y: middle.y - 17.7, width: 90.1, height: 60.9),
                           CGRect(x: 100, y: 10, width: 1100, height: 600)] {
                let detail = try frame.detail(x: region.minX, y: region.minY, width: region.width, height: region.height)
                XCTAssertTrue(detail.region.insetBy(dx: -1e-6, dy: -1e-6).contains(region))
                XCTAssertLessThan(detail.region.width - region.width, 2 / scaleX + 1e-6)
                let found = try XCTUnwrap(Picture(detail.jpeg).brightCenter())
                let point = try XCTUnwrap(detail.framePoint(found.x, found.y))
                XCTAssertEqual(point.x, middle.x, accuracy: 1, "\(width) x \(height)")
                XCTAssertEqual(point.y, middle.y, accuracy: 1, "\(width) x \(height)")
                XCTAssertEqual(detail.framePoint(0, 0), detail.region.origin)
                XCTAssertNil(detail.framePoint(detail.pixels.width, 0))
                XCTAssertNil(detail.framePoint(0, -1))
                XCTAssertNil(detail.framePoint(.nan, 0))
            }
        }
    }

    // MARK: How long captures live

    func testARequestKeepsItsCaptureWhileNewerFramesPass() throws {
        let screen = LiveScreen(onFailure: {})
        let seen = try show(capture(1920, 1200) { _, _ in Self.red }, on: screen)
        let newer = try capture(1920, 1200) { _, _ in Self.blue }
        weak var passing: OriginalBuffer?
        for _ in 0..<20 {
            try autoreleasepool { passing = try show(newer, on: screen).original }
        }
        XCTAssertNotNil(passing, "The newest frame keeps its capture")
        XCTAssertEqual(try Picture(seen.detail(x: 0, y: 0, width: 50, height: 50).jpeg).at(20, 20).name, "red")
        try autoreleasepool { _ = try show(newer, on: screen) }
        XCTAssertNil(passing, "A frame nobody refers to gives its capture back")
    }

    func testOnlyABoundedNumberOfCapturesStaysAliveAndStopReleasesThemAll() async throws {
        let screen = LiveScreen(onFailure: {}), buffer = try capture(1920, 1200) { _, _ in Self.white }
        let frames = try (0..<OriginalStore.limit + 2).map { _ in try show(buffer, on: screen) }
        XCTAssertEqual(frames.map { $0.original?.buffer != nil }, [false, false] + Array(repeating: true, count: OriginalStore.limit))
        assertProblem(.expired) { try frames[0].detail(x: 0, y: 0, width: 10, height: 10) }
        XCTAssertNoThrow(try frames[2].detail(x: 0, y: 0, width: 10, height: 10))

        await screen.stop()
        XCTAssertNil(screen.latest)
        for frame in frames { assertProblem(.expired) { try frame.detail(x: 0, y: 0, width: 10, height: 10) } }
    }

    /// The thread of a failure takes the picture away first. Nothing late brings it back.
    func testAFailedCaptureHasNoPictureAndTellsItsOwnerOnce() throws {
        let failures = Counter(), ours = NSObject(), other = NSObject(), box = ScreenBox()
        let screen = LiveScreen { [box] in
            XCTAssertTrue(box.screen?.latest == nil, "gone before anyone is told")
            _ = failures.next()
        }
        box.screen = screen
        XCTAssertTrue(screen.begin(ours))
        let buffer = try capture(1280, 800) { _, _ in Self.white }, geometry = LiveGeometry(display: CGRect(x: 0, y: 0, width: 1280, height: 800), longEdge: 1280)
        screen.accept(buffer, geometry: geometry, capturedAt: nowMs(), from: other)
        XCTAssertTrue(screen.latest == nil, "not the capture of this session")
        screen.accept(buffer, geometry: geometry, capturedAt: 5, from: ours)
        screen.confirm(from: other)
        XCTAssertEqual(screen.checkedAt, 5)
        screen.confirm(from: ours)
        XCTAssertGreaterThan(screen.checkedAt, 5)
        let held = try some(screen.latest)

        screen.fail(from: other)
        XCTAssertEqual(failures.count, 0)
        XCTAssertFalse(screen.latest == nil)
        screen.fail(from: ours)
        screen.fail(from: ours)
        XCTAssertEqual(failures.count, 1)
        screen.accept(buffer, geometry: geometry, capturedAt: nowMs(), from: ours)
        screen.confirm(from: ours)
        XCTAssertTrue(screen.latest == nil)
        XCTAssertEqual(screen.checkedAt, 0)
        assertProblem(.expired) { try held.detail(x: 0, y: 0, width: 10, height: 10) }
        XCTAssertFalse(screen.begin(ours), "a failed capture does not start again")
    }

    func testStoppingIsNoFailureAndNothingLateCounts() async throws {
        let failures = Counter(), ours = NSObject(), screen = LiveScreen { _ = failures.next() }
        _ = screen.begin(ours)
        await screen.stop()
        screen.fail(from: ours)
        let buffer = try capture(64, 40) { _, _ in Self.white }
        screen.accept(buffer, geometry: LiveGeometry(display: CGRect(x: 0, y: 0, width: 64, height: 40), longEdge: 1280), capturedAt: 1, from: ours)
        XCTAssertTrue(screen.latest == nil)
        XCTAssertEqual(failures.count, 0)
    }

    func testQuietIndependentMenuRequiresOneFreshFilteredSample() async throws {
        let screen = LiveScreen(onFailure: { XCTFail() }), source = NSObject(), calls = Counter()
        let buffer = try capture(200, 120) { _, _ in Self.white }
        let surface = LiveGeometry(display: CGRect(x: 900, y: -120, width: 200, height: 120), longEdge: 1280, applicationPID: 42)
        XCTAssertTrue(screen.begin(source, refresh: { complete in
            _ = calls.next()
            complete(buffer)
        }))
        screen.accept(buffer, geometry: surface, capturedAt: 1, from: source)
        let frame = try XCTUnwrap(screen.latest)
        let transition = try XCTUnwrap(MenuTransition(step: Step(line: "menu 60 35 hover"),
            native: false, live: true, holding: false, before: frame, input: nowMs() - 470, pid: 42))
        let ready = await transition.observe(screen, valid: { true })
        XCTAssertEqual(ready?.id, 2)
        XCTAssertEqual(ready?.geometry, surface)
        XCTAssertEqual(calls.count, 1)
        XCTAssertGreaterThan(screen.checkedAt, transition.input)
        screen.accept(buffer, geometry: surface, capturedAt: 2, from: source)
        XCTAssertEqual(screen.latest?.id, ready?.id, "a buffered frame cannot replace the fresh menu")
        XCTAssertEqual(screen.checkedAt, ready?.capturedAt)
        await screen.stop()
    }

    func testRefreshCannotCrossSurfacesReplaceANewerFrameOrReviveAStoppedCapture() async throws {
        let screen = LiveScreen(onFailure: { XCTFail() }), source = NSObject()
        var completions: [(CVPixelBuffer?) -> Void] = []
        let bounds = CGRect(x: 900, y: -120, width: 200, height: 120)
        let surface = LiveGeometry(display: bounds, longEdge: 1280, applicationPID: 42)
        let buffer = try capture(200, 120) { _, _ in Self.white }
        XCTAssertTrue(screen.begin(source, refresh: { completions.append($0) }))
        screen.accept(buffer, geometry: surface, capturedAt: 1, from: source)
        screen.requestRefresh(for: LiveGeometry(display: bounds, longEdge: 1280))
        screen.requestRefresh(for: LiveGeometry(display: bounds, longEdge: 1280, applicationPID: 43))
        XCTAssertTrue(completions.isEmpty)
        screen.requestRefresh(for: surface)
        screen.confirm(from: source)
        let newer = screen.checkedAt
        try XCTUnwrap(completions.first)(buffer)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(screen.checkedAt, newer)
        XCTAssertEqual(screen.latest?.id, 1)
        screen.requestRefresh(for: surface)
        XCTAssertEqual(completions.count, 2)
        await screen.stop()
        try XCTUnwrap(completions.last)(buffer)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNil(screen.latest)
        XCTAssertEqual(screen.checkedAt, 0)
    }

    @MainActor func testQuietAppRefreshesBeforeMatchingANamedMenuAndConfirmingAField() async throws {
        let screen = LiveScreen(onFailure: { XCTFail() }), source = NSObject(), calls = Counter()
        let desktop = FakeDesktop()
        desktop.matches = [CGPoint(x: 65, y: 45)]
        desktop.targets = [known("Open", role: "AXMenuItem")]
        desktop.pointerWindowID = 4
        desktop.windowList.insert(WindowStamp(id: 4, pid: 42, bounds: desktop.displayRect,
                                              isOwn: false, layer: 101), at: 0)
        let surface = LiveGeometry(display: desktop.displayRect, longEdge: 1280, applicationPID: 42)
        let buffer = try capture(200, 120) { _, _ in Self.white }
        XCTAssertTrue(screen.begin(source, refresh: { complete in
            _ = calls.next()
            complete(buffer)
        }))
        screen.accept(buffer, geometry: surface, capturedAt: 1, from: source)
        let unscoped = await LiveBrain.resolve(.click("Open"), frames: screen, desktop: desktop, expectedPID: 42,
                                               geometry: surface, earliest: nil, valid: { true }, timeout: 100)
        guard case .unavailable = unscoped else { return XCTFail("A desktop cannot act on a filtered capture") }
        XCTAssertEqual(calls.count, 0)
        desktop.applicationPID = 42
        let menu = await LiveBrain.resolve(.click("Open"), frames: screen, desktop: desktop, expectedPID: 42,
                                           geometry: surface, earliest: nil, valid: { true }, timeout: 650)
        guard case .click(let click) = menu else { return XCTFail("Expected a fresh reading of the menu") }
        XCTAssertEqual(click.frame.id, 2)
        XCTAssertEqual(calls.count, 1)
        let field = await LiveBrain.resolve(.field, frames: screen, desktop: desktop, expectedPID: 42,
                                            geometry: surface, earliest: nowMs(), valid: { true }, timeout: 650)
        guard case .field = field else { return XCTFail("Field needs a second check after input") }
        XCTAssertEqual(calls.count, 3)
        await screen.stop()
    }

    // MARK: The 1280 image

    func testTheFrameStillDescribesThe1280Image() throws {
        let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let geometry = LiveGeometry(display: display, longEdge: 1280)
        let buffer = try capture(3456, 2234) { x, _ in x < 1728 ? [10, 200, 90, 255] : Self.white }
        let frame = try some(FrameScaler().frame(id: 7, from: buffer, geometry: geometry, capturedAt: 42))
        XCTAssertEqual(frame.id, 7)
        XCTAssertEqual(frame.capturedAt, 42)
        XCTAssertEqual(frame.geometry, geometry)
        XCTAssertEqual([frame.width, frame.height], [1280, 827])
        XCTAssertEqual(frame.pixels.count, 1280 * 827 * 4)
        XCTAssertEqual(Array(frame.pixels[400..<404]), [10, 200, 90, 255], "BGRA values pass through unconverted")
        XCTAssertEqual(frame.signature.count, Signature.columns * Signature.rows)
        XCTAssertEqual([frame.signature[0], frame.signature[63]], [125, 255])
        let picture = try Picture(frame.jpeg)
        XCTAssertEqual([picture.width, picture.height], [1280, 827])
    }

    func testADisplaySmallerThanTheImageLimitIsNotScaled() throws {
        let frame = try frame(capture(1024, 640) { x, _ in x % 2 == 0 ? Self.black : Self.white })
        XCTAssertEqual([frame.width, frame.height], [1024, 640])
        XCTAssertEqual(Array(frame.pixels[0..<8]), Self.black + Self.white)
        let detail = try frame.detail(x: 100, y: 100, width: 50, height: 30)
        XCTAssertEqual(detail.region, CGRect(x: 100, y: 100, width: 50, height: 30))
        XCTAssertEqual(detail.pixels, CGSize(width: 50, height: 30))
    }

    func testNativeSizeFollowsTheDisplayScale() {
        XCTAssertEqual(LiveScreen.nativeSize(points: CGSize(width: 1512, height: 982), scale: 2), CGSize(width: 3024, height: 1964))
        XCTAssertEqual(LiveScreen.nativeSize(points: CGSize(width: 1920, height: 1080), scale: 1), CGSize(width: 1920, height: 1080))
        XCTAssertEqual(LiveScreen.nativeSize(points: CGSize(width: 1920, height: 1080), scale: 0), CGSize(width: 1920, height: 1080))
    }

    /// Prints the cost. The limit only catches a mistake of scale, since build machines differ.
    func testCostPerFrame() throws {
        let scaler = FrameScaler()
        for (width, height) in [(1280, 800), (3456, 2234), (5120, 2880)] {
            let buffer = try capture(width, height) { x, y in (x / 7 + y / 11) % 3 == 0 ? Self.black : Self.white }
            let geometry = LiveGeometry(display: CGRect(x: 0, y: 0, width: width, height: height), longEdge: 1280)
            _ = scaler.frame(id: 0, from: buffer, geometry: geometry, capturedAt: 0) // compiles the GPU programs
            let rounds = 30, started = nowMs(), cpu = clock()
            for id in 1...rounds {
                autoreleasepool { _ = scaler.frame(id: id, from: buffer, geometry: geometry, capturedAt: 0) }
            }
            let wall = (nowMs() - started) / Double(rounds)
            let busy = Double(clock() - cpu) / Double(CLOCKS_PER_SEC) * 1000 / Double(rounds)
            print(String(format: "%d x %d: %.1f ms per frame, %.1f ms of CPU", width, height, wall, busy))
            XCTAssertLessThan(wall, 500)
        }
    }

    // MARK: Helpers

    /// Not `XCTUnwrap`: XCTest describes what it is given, and spelling out 4 MB of pixels takes a second.
    private func some(_ frame: LiveFrame?) throws -> LiveFrame {
        guard let frame else { throw DetailProblem.unavailable }
        return frame
    }

    private func frame(_ buffer: CVPixelBuffer) throws -> LiveFrame {
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let geometry = LiveGeometry(display: CGRect(origin: .zero, size: size), longEdge: 1280)
        return try some(FrameScaler().frame(id: 1, from: buffer, geometry: geometry, capturedAt: 1))
    }

    private func show(_ buffer: CVPixelBuffer, on screen: LiveScreen) throws -> LiveFrame {
        let display = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        screen.accept(buffer, geometry: LiveGeometry(display: display, longEdge: 1280), capturedAt: nowMs(), from: nil)
        return try some(screen.latest)
    }

    /// A capture as ScreenCaptureKit delivers it: BGRA, row 0 at the top.
    private func capture(_ width: Int, _ height: Int, _ color: (Int, Int) -> [UInt8]) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
        for y in 0..<height {
            for x in 0..<width {
                let c = color(x, y)
                base[y * stride + x] = UInt32(c[0]) | UInt32(c[1]) << 8 | UInt32(c[2]) << 16 | UInt32(c[3]) << 24
            }
        }
        return buffer
    }

    private func assertProblem(_ problem: DetailProblem, line: UInt = #line, _ body: () throws -> FrameDetail) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? DetailProblem, problem, line: line) }
    }
}

/// A decoded JPEG, row 0 at the top.
private struct Picture {
    let width: Int, height: Int
    private var bytes: [UInt8]

    init(_ jpeg: Data) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        (width, height) = (image.width, image.height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    func at(_ x: Int, _ y: Int) -> (red: Int, green: Int, blue: Int, name: String) {
        let i = (y * width + x) * 4, (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        let name = r > 180 && g < 90 && b < 90 ? "red" : g > 180 && r < 130 && b < 90 ? "green" : b > 180 && r < 90 && g < 90 ? "blue" : "other"
        return (r, g, b, name)
    }

    /// Middle of everything bright, in pixel edges like the mark it is compared with.
    func brightCenter() -> CGPoint? {
        var (sumX, sumY, count) = (0.0, 0.0, 0.0)
        for y in 0..<height {
            for x in 0..<width where bytes[(y * width + x) * 4 + 1] > 128 {
                sumX += Double(x) + 0.5; sumY += Double(y) + 0.5; count += 1
            }
        }
        return count > 0 ? CGPoint(x: sumX / count, y: sumY / count) : nil
    }
}

private final class ScreenBox: @unchecked Sendable { weak var screen: LiveScreen? }
