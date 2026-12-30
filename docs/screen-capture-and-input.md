# Screen Capture and Input

Glance has two independent options under **Settings → Screen capture & input**: one keeps Glance's windows out of screen shares and recordings where macOS supports it, and one gives typing and clicks a natural rhythm. You can use either without the other.

## What screen shares and pages can see

Screen-sharing and recording apps capture whatever is visible on the shared screen, including notifications, overlays and the menu bar. Some take periodic still images, and some record short screen video.

While a site is open, its pages and browser extensions can also observe typing and entered text, when you cut, copy or paste and how much text moved, pointer activity, whether the page is in focus and how long you have been idle, titles and addresses of other tabs you visit, installed extension names, and voice recordings on sites that ask. Pages can also notice synthetic input when keys or buttons release instantly, text appears without keyboard events, or modifier keys stay held without a key.

## Hide from screen capture

Turn on **Hide from screen capture** to keep Glance out of other apps' captures where macOS supports it.

- Every Glance window — the capsule and Visi, the answer bubble, the pointer and annotations, Settings, Task History, the voice-test window and the save sheet — is marked `NSWindow.sharingType = .none`.
- Visi turns into a small ghost, and so does the menu-bar icon, so you can see at a glance that the setting is on. It does not control whether another app honors the setting.
- Glance watches for windows that appear later, so SwiftUI context menus, popovers, tooltips, menus and sheets are marked when they open. Window notifications catch normal windows, sheets and popovers immediately. Menus are not announced that way, so a short common-run-loop timer runs only while a menu is open and stops when it closes, leaving no polling while Glance is idle.
- Glance's menu-bar icon is hidden while Execute runs and is marked non-shareable when it is visible.
- Turn it off to record Glance yourself.

<img src="assets/visi-ghost.png" width="100%" alt="Visi as a ghost while listening, thinking, working and delighted.">

Apple calls `sharingType = .none` a legacy constant and does not guarantee that every capture path honors it. The setting is worded this way in the UI. Sharing a single browser tab or window already excludes overlapping windows; entire-screen sharing is the case this setting protects.

### Capture verification

On macOS 27.3, a solid red test window marked `sharingType = .none` was omitted from the display capture, while the same window marked `.readOnly` appeared:

| Capture path | `.readOnly` control | `.none` |
| --- | --- | --- |
| macOS `screencapture -x` still screenshot | red sampled | omitted |
| macOS `screencapture -x -v -V1` video frame | red sampled | omitted |
| ScreenCaptureKit `SCScreenshotManager` full-display capture | red sampled | omitted |
| ScreenCaptureKit `SCStream` full-display video frame | red sampled | omitted |

`Scripts/verify-capture-privacy.sh` repeats the still, the first video frame (when `ffmpeg` is available), the ScreenCaptureKit `SCScreenshotManager` and the `SCStream` full-display video frame checks on the current Mac; all eight checks passed on macOS 27.3. `SCStream` is the full-display video path used by ScreenCaptureKit-based capture apps such as current Chrome. Run the script before relying on the setting, and confirm your own recording app as needed: Zoom, Google Meet, Microsoft Teams, OBS and QuickTime Player use the same macOS capture services on current versions but can differ by version or capture mode. At the time of this writing Zoom and QuickTime Player were installed but were not driven through a live call or their recording UI; Meet, Teams and OBS were not installed, and Chrome's own `getDisplayMedia` window was not driven end to end in the test environment because its ScreenCaptureKit display lookup failed there before capture began. Entire-screen sharing relies on this WindowServer capture path; sharing a single browser tab or window is an extra safeguard if a recording app uses a different path.

## Natural input timing

Turn on **Natural input timing** to make typing and clicks follow the rhythm of ordinary hand input and give pages ordinary keyboard and pointer events.

### Keyboard

- Typed text is sent one grapheme at a time instead of in eight-character batches.
- Printable ASCII uses its real US-layout virtual key code and Shift flag, with the Unicode string kept so other keyboard layouts still type the right character. Page scripts see normal `code`, `keyCode`, `key` and `shiftKey` values rather than virtual key 0 for every character.
- **Typing speed** sets a target of 30–240 words per minute in steps of five. The default is 100 WPM. Changes apply to the next typing command, including within a session.
- Glance counts five characters per word and scales both key holds and pauses. Short passages, slow focus checks and model decisions can reduce the observed speed.
- Before typing, Glance pauses briefly plus a short reading time that grows with the passage length.
- Long passages use separate typing commands. Each command checks the current field again before it starts.
- The gap between keys varies, with extra pauses after spaces, punctuation and sentences, hand alternation, occasional longer thinking pauses and short typing bursts.
- Passages of 24 or more graphemes occasionally include an adjacent-key typo followed by Backspace and the correct character, as ordinary typing does. The speed target is normalized over the final text, so corrections do not make the observed speed too fast. If input stops between the wrong key and Backspace, one mistyped character can remain until the next turn sees the field.
- Shortcut modifiers are pressed with the key and released with it. Interrupting a press releases the key and its modifiers immediately.
- Glance still types through keyboard events; it never pastes typed text from the clipboard.

### Pointer

- In Full Desktop, single clicks, right-clicks and double-clicks in the foreground app move the Mac pointer to the checked target, even when **Use Mac pointer for desktop menus** is off. Hiding Glance’s animated pointer leaves the Mac pointer visible.
- Independent control and clicks directed to background windows keep their existing window-specific routing.
- The pointer glides along a gently varied curve and slows as it reaches the target. At the default speed, planned travel takes 65–220 ms depending on distance. Glance checks the target again before pressing.
- **Pointer speed** ranges from 10% to 200% in 10% steps. The default is 100%. Changes apply to the next glide. At 10%, travel takes ten times as long as at the default speed. At 200%, it takes half as long. Typing, click holds and double-click spacing are independent of this setting.
- Normal intermediate steps post real `mouseMoved` events along the curve, so pages and apps see a continuous approach with acceleration and deceleration rather than a teleport. Native menu navigation moves quietly until its final move event so passing over rows cannot hover unrelated controls. The final move and click at the target follow a short 25–65 ms settle pause.
- Mouse buttons stay down for about 55–125 ms.
- Double-clicks leave a gap between clicks and recheck the target before the second press.
- Event timestamps are refreshed at post time so the press and release are measurably separate.

### Focus and browser tabs

Glance's model requests come from the native app, not from Chrome, so they add no browser tab, title, URL or page history. Glance's panels are non-activating and remain out of captures while **Hide from screen capture** is on. When **Natural input timing** or **Hide from screen capture** is on during a live session, opening **Settings…** or **Task History…** brings the window forward without activating Glance or taking focus from the page; click the window to use it. Unless you ask Glance to open a site there is no new browser tab. Copying an answer with the bubble's right-click menu still uses the clipboard because you asked for it.

## Quick-hide overlays

Press **⌃⌥⌘H** anywhere to hide or restore all Glance floating overlays at once: the capsule, answer bubble, drawings and pointer. It uses a system-wide Carbon hot key, so it works while another app has focus and does not require Accessibility permission. Opening the task composer restores hidden overlays. The other Glance state, task, answer and guidance are kept while hidden.

## Using it

1. Open **Settings… → Screen capture & input** and turn on either or both options. Earlier saved choices migrate automatically to these settings.
2. Choose **Start Now**. With capture hiding on, the menu-bar icon hides while the session runs.
3. Start sharing your screen when ready. Choosing a single browser tab or window also excludes overlapping windows; with entire-screen sharing Glance's windows are left out where supported.
4. Use Glance by voice or with the capsule as usual. Press **⌃⌥⌘H** to hide or restore overlays immediately.
5. Choose **End Session** when finished. The settings stay as you left them.

Typing is intentionally paced, so long passages take longer than in the default mode. These options cover what Glance shows in captures and how its input appears to pages and apps: screen sharing, keyboard events, pointer paths, clipboard use, focus, idle time and browser tabs. The text is still visible to the app you type into, and a recording app can ignore `sharingType = .none` if a future macOS version changes capture behavior.
