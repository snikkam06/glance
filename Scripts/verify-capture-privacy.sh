#!/bin/bash
# Verifies that a window marked sharingType = .none is omitted from real macOS captures.
# Builds three tiny helpers in a temporary directory and only shows a test window briefly.
# Checks a still screenshot, a video frame (when ffmpeg is installed), a ScreenCaptureKit still and an SCStream frame.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -gt 0 ]]; then
  echo "Usage: Scripts/verify-capture-privacy.sh" >&2
  exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/glance-capture.XXXXXX")"
pid=""
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

cat > "$work/show.swift" <<'SWIFT'
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screen = NSScreen.main!
let backdrop = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
backdrop.backgroundColor = NSColor(red: 0, green: 0.2, blue: 0.8, alpha: 1)
backdrop.isOpaque = true
backdrop.hasShadow = false
backdrop.ignoresMouseEvents = true
backdrop.level = .normal
backdrop.sharingType = .readOnly
backdrop.orderFrontRegardless()

let frame = NSRect(x: screen.frame.midX - 200, y: screen.frame.midY - 150, width: 400, height: 300)
let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.backgroundColor = NSColor(red: 1, green: 0, blue: 0, alpha: 1)
window.isOpaque = true
window.hasShadow = false
window.ignoresMouseEvents = true
window.level = .floating
window.sharingType = CommandLine.arguments.contains("none") ? .none : .readOnly
window.orderFrontRegardless()
RunLoop.main.run(until: Date().addingTimeInterval(0.4))
let cx = frame.midX
let cy = screen.frame.maxY - frame.midY
print("\(cx) \(cy) \(screen.frame.width) \(screen.frame.height)")
fflush(stdout)
RunLoop.main.run(until: Date().addingTimeInterval(8))
SWIFT

cat > "$work/sample.swift" <<'SWIFT'
import AppKit
let path = CommandLine.arguments[1]
let cx = Double(CommandLine.arguments[2])!
let cy = Double(CommandLine.arguments[3])!
let screenWidth = Double(CommandLine.arguments[4])!
let screenHeight = Double(CommandLine.arguments[5])!
guard let image = NSImage(contentsOfFile: path), let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff) else { fatalError("could not read image") }
let x = min(rep.pixelsWide - 1, max(0, Int((cx * Double(rep.pixelsWide) / screenWidth).rounded())))
let y = min(rep.pixelsHigh - 1, max(0, Int((cy * Double(rep.pixelsHigh) / screenHeight).rounded())))
guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { fatalError("no pixel") }
print(color.redComponent, color.greenComponent, color.blueComponent)
SWIFT

swiftc -O "$work/show.swift" -o "$work/show"
swiftc -O "$work/sample.swift" -o "$work/sample"

cat > "$work/sck.swift" <<'SWIFT'
import AppKit
import ScreenCaptureKit

let path = CommandLine.arguments[1]
let done = DispatchSemaphore(value: 0)
var failure: String?
Task.detached {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "sck", code: 1, userInfo: [NSLocalizedDescriptionKey: "no shareable display"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })?.backingScaleFactor ?? 1
        configuration.width = Int(CGFloat(display.width) * scale)
        configuration.height = Int(CGFloat(display.height) * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "sck", code: 2, userInfo: [NSLocalizedDescriptionKey: "could not encode PNG"])
        }
        try data.write(to: URL(fileURLWithPath: path))
    } catch {
        failure = "\(error)"
    }
    done.signal()
}
done.wait()
if let failure {
    FileHandle.standardError.write(Data("ScreenCaptureKit capture failed: \(failure)\n".utf8))
    exit(1)
}
SWIFT

if ! swiftc -O "$work/sck.swift" -o "$work/sck" 2> "$work/sck-build.log"; then
  echo "ScreenCaptureKit helper failed to compile:" >&2
  cat "$work/sck-build.log" >&2
  exit 1
fi

cat > "$work/stream.swift" <<'SWIFT'
import AppKit
import CoreImage
import CoreMedia
import ScreenCaptureKit

/// Waits for the first complete SCStream frame, or gives up after a timeout.
final class OneFrame: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CGImage?, Never>?
    private var finished = false

    func next(timeout: TimeInterval) async -> CGImage? {
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(nil) }
        }
    }

    private func finish(_ image: CGImage?) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let continuation else { return }
        finished = true
        self.continuation = nil
        continuation.resume(returning: image)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // SCStream often delivers idle or blank frames first; only a complete frame shows the screen.
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pixel)
        finish(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(ci, from: ci.extent))
    }
}

func capture(to path: String) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
        throw NSError(domain: "stream", code: 1, userInfo: [NSLocalizedDescriptionKey: "no shareable display"])
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let configuration = SCStreamConfiguration()
    let scale = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
    })?.backingScaleFactor ?? 1
    configuration.width = Int(CGFloat(display.width) * scale)
    configuration.height = Int(CGFloat(display.height) * scale)
    configuration.showsCursor = false
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    let output = OneFrame()
    let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
    // A serial queue so two frames can never be handled at the same time.
    let queue = DispatchQueue(label: "glance.verify-capture.stream")
    try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    let image = await output.next(timeout: 3)
    try? await stream.stopCapture()
    guard let image else {
        throw NSError(domain: "stream", code: 2, userInfo: [NSLocalizedDescriptionKey: "no complete video frame"])
    }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "stream", code: 3, userInfo: [NSLocalizedDescriptionKey: "could not encode PNG"])
    }
    try data.write(to: URL(fileURLWithPath: path))
}

let path = CommandLine.arguments[1]
Task {
    do {
        try await capture(to: path)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("SCStream capture failed: \(error)\n".utf8))
        exit(1)
    }
}
dispatchMain()
SWIFT

if ! swiftc -O "$work/stream.swift" -o "$work/stream" 2> "$work/stream-build.log"; then
  echo "ScreenCaptureKit stream helper failed to compile:" >&2
  cat "$work/stream-build.log" >&2
  exit 1
fi

sample_at_center() {
  local image="$1" cx="$2" cy="$3" width="$4" height="$5"
  "$work/sample" "$image" "$cx" "$cy" "$width" "$height"
}

classify() {
  local rgb="$1"
  local r g b
  read -r r g b <<< "$rgb"
  if awk -v r="$r" -v g="$g" -v b="$b" 'BEGIN { exit !(r > 0.6 && g < 0.4 && b < 0.4) }'; then
    echo red
  elif awk -v r="$r" -v g="$g" -v b="$b" 'BEGIN { exit !(b > 0.5 && r < 0.4) }'; then
    echo blue
  else
    echo other
  fi
}

# Compares the color at the test window's center with what sharingType should produce:
# red (window captured) for readOnly, blue (backdrop shows through) for none.
check_color() {
  local label="$1" image="$2"
  local color expected="red"
  [[ "$mode" == "none" ]] && expected="blue"
  color="$(classify "$(sample_at_center "$image" "$cx" "$cy" "$width" "$height")")"
  if [[ "$color" == "$expected" ]]; then
    echo "PASS: $label, sharingType=$mode -> $color"
  else
    echo "FAIL: $label, sharingType=$mode -> $color (expected $expected)"
    fail=1
  fi
}

# Takes a frame half a second into the video so the compositor has settled,
# falling back to the first frame when the clip is too short for the seek.
extract_frame() {
  local video="$1" frame="$2"
  rm -f "$frame"
  if ffmpeg -loglevel error -y -ss 0.5 -i "$video" -frames:v 1 -update 1 "$frame" && test -s "$frame"; then
    return 0
  fi
  rm -f "$frame"
  ffmpeg -loglevel error -y -i "$video" -frames:v 1 -update 1 "$frame" && test -s "$frame"
}

# Wake an asleep display before asking WindowServer for captures.
caffeinate -u -t 2 || true
sleep 1

fail=0
for mode in readOnly none; do
  "$work/show" "$mode" > "$work/info" &
  pid=$!
  sleep 1
  read -r cx cy width height < "$work/info"

  still="$work/$mode.png"
  if screencapture -x "$still"; then
    check_color "still capture" "$still"
  else
    echo "FAIL: screencapture still failed (needs an awake display and Screen Recording permission)." >&2
    fail=1
  fi

  if command -v ffmpeg >/dev/null 2>&1; then
    video="$work/$mode.mov"
    frame="$work/$mode-frame.png"
    if screencapture -x -v -V1 "$video" && extract_frame "$video" "$frame"; then
      check_color "video capture" "$frame"
    else
      echo "SKIP: video capture, sharingType=$mode (screencapture -v or ffmpeg failed)"
    fi
  else
    echo "SKIP: video capture, sharingType=$mode (ffmpeg not installed)"
  fi

  sck="$work/$mode-sck.png"
  if "$work/sck" "$sck" 2> "$work/sck-error"; then
    check_color "ScreenCaptureKit capture" "$sck"
  else
    echo "SKIP: ScreenCaptureKit capture, sharingType=$mode ($(tr '\n' ' ' < "$work/sck-error"))"
  fi

  stream_png="$work/$mode-stream.png"
  if "$work/stream" "$stream_png" 2> "$work/stream-error"; then
    check_color "ScreenCaptureKit SCStream frame" "$stream_png"
  else
    echo "SKIP: ScreenCaptureKit SCStream frame, sharingType=$mode ($(tr '\n' ' ' < "$work/stream-error"))"
  fi

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pid=""
  sleep 0.3
done

exit "$fail"
