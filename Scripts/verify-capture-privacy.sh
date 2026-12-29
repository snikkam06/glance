#!/bin/bash
# Verifies that a window marked sharingType = .none is omitted from real macOS captures.
# Builds three tiny helpers in a temporary directory and only shows a test window briefly.
# Checks a still screenshot, a video frame (when ffmpeg is installed) and a ScreenCaptureKit capture.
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
  if ! screencapture -x "$still"; then
    echo "FAIL: screencapture still failed (needs an awake display and Screen Recording permission)." >&2
    fail=1
  else
    color="$(classify "$(sample_at_center "$still" "$cx" "$cy" "$width" "$height")")"
    expected="red"
    [[ "$mode" == "none" ]] && expected="blue"
    if [[ "$color" == "$expected" ]]; then
      echo "PASS: still capture, sharingType=$mode -> $color"
    else
      echo "FAIL: still capture, sharingType=$mode -> $color (expected $expected)"
      fail=1
    fi
  fi

  if command -v ffmpeg >/dev/null 2>&1; then
    video="$work/$mode.mov"
    frame="$work/$mode-frame.png"
    if screencapture -x -v -V1 "$video" && ffmpeg -loglevel error -y -ss 0.5 -i "$video" -frames:v 1 "$frame"; then
      color="$(classify "$(sample_at_center "$frame" "$cx" "$cy" "$width" "$height")")"
      expected="red"
      [[ "$mode" == "none" ]] && expected="blue"
      if [[ "$color" == "$expected" ]]; then
        echo "PASS: video capture, sharingType=$mode -> $color"
      else
        echo "FAIL: video capture, sharingType=$mode -> $color (expected $expected)"
        fail=1
      fi
    else
      echo "SKIP: video capture, sharingType=$mode (screencapture -v or ffmpeg failed)"
    fi
  else
    echo "SKIP: video capture, sharingType=$mode (ffmpeg not installed)"
  fi

  sck="$work/$mode-sck.png"
  if "$work/sck" "$sck" 2> "$work/sck-error"; then
    color="$(classify "$(sample_at_center "$sck" "$cx" "$cy" "$width" "$height")")"
    expected="red"
    [[ "$mode" == "none" ]] && expected="blue"
    if [[ "$color" == "$expected" ]]; then
      echo "PASS: ScreenCaptureKit capture, sharingType=$mode -> $color"
    else
      echo "FAIL: ScreenCaptureKit capture, sharingType=$mode -> $color (expected $expected)"
      fail=1
    fi
  else
    echo "SKIP: ScreenCaptureKit capture, sharingType=$mode ($(tr '\n' ' ' < "$work/sck-error"))"
  fi

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pid=""
  sleep 0.3
done

exit "$fail"
