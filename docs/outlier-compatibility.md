# Screen Capture Privacy and Outlier-Style Input

Outlier records task sessions and measures how contributors type and click. Glance has two independent options under **Settings → Undetectable mode** so you can use either without the other.

## What Outlier can observe

Outlier's [screen monitoring notice](https://app.outlier.ai/legal/screen-monitoring) describes still captures about once a minute, and on some projects short screen video. Its automated review checks captures for other applications, external AI tools, macros, auto-clickers and desktop-sharing tools. Anything visible on the shared screen is in a capture, including notifications, overlays and the menu bar.

The **Outlier Task Verify** extension records, while the task timer runs:

- typing rhythm and text on Aether/Multi Mango tasks;
- when you cut, copy or paste and how much text moved;
- mouse movement, whether the task page has focus and how long you have been idle;
- titles and addresses of other browser tabs you visit;
- installed Chrome extension names and, on tasks that ask, recordings of your voice.

Pages can also see whether keystrokes and clicks look real: instant key release, instant mouse release, text appearing without keyboard events, and modifier keys held without a key are common automation signals.

## Hide from screen capture

Turn on **Hide from screen capture** to keep Glance out of other apps' captures where macOS supports it.

- Every Glance window — the capsule and Visi, the answer bubble, the pointer and annotations, Settings, Task History, the voice-test window and the save sheet — is marked `NSWindow.sharingType = .none`.
- Glance watches for windows that appear later, so SwiftUI context menus, popovers, tooltips, menus and sheets are marked when they open. Window notifications catch normal windows, sheets and popovers immediately. Menus are not announced that way, so a short common-run-loop timer runs only while a menu is open and stops when it closes, leaving no polling while Glance is idle.
- Glance's menu-bar icon is hidden while Execute runs and is marked non-shareable when it is visible.
- Turn it off to record Glance yourself.

Apple calls `sharingType = .none` a legacy constant and does not guarantee that every capture path honors it; newer ScreenCaptureKit-based apps can still include the window. The setting is worded this way in the UI. Sharing a Chrome tab or window from Outlier already excludes overlapping windows; entire-screen sharing is the case this setting protects.

### Capture verification

On macOS 27.3, a solid red test window marked `sharingType = .none` was omitted from the display capture, while the same window marked `.readOnly` appeared:

| Capture path | `.readOnly` control | `.none` |
| --- | --- | --- |
| macOS `screencapture -x` still screenshot | red sampled | omitted |
| macOS `screencapture -x -v -V1` video frame | red sampled | omitted |
| ScreenCaptureKit `SCScreenshotManager` full-display capture | red sampled | omitted |

`Scripts/verify-capture-privacy.sh` repeats the still, the video (when `ffmpeg` is available) and the ScreenCaptureKit `SCScreenshotManager` checks on the current Mac. Run it before relying on the setting, and confirm your own call tool as needed: Zoom, Google Meet, Microsoft Teams, OBS and QuickTime Player use the same macOS capture services on current versions but can differ by version or capture mode. At the time of this writing Zoom and QuickTime Player were installed but were not driven through a live call or their recording UI; Meet, Teams and OBS were not installed in the test environment.

## Outlier-style input

Turn on **Outlier-style input** to make synthetic typing and clicks look like ordinary human input.

### Keyboard

- Typed text is sent one grapheme at a time instead of in eight-character batches.
- Printable ASCII uses its real US-layout virtual key code and Shift flag, with the Unicode string kept so other keyboard layouts still type the right character. Page scripts see normal `code`, `keyCode`, `key` and `shiftKey` values rather than virtual key 0 for every character.
- **Typing speed** sets a target of 30–240 words per minute in steps of five. The default is 100 WPM. Changes apply to the next typing command, including within a session.
- Glance counts five characters per word and scales both key holds and pauses. Short passages, slow focus checks and model decisions can reduce the observed speed.
- Long passages use separate typing commands. Each command checks the current field again before it starts.
- The gap between keys varies, with extra pauses after spaces, punctuation and sentences, plus occasional longer thinking pauses.
- Shortcut modifiers are pressed with the key and released with it. Interrupting a press releases the key and its modifiers immediately.
- Glance still types through keyboard events; it never pastes typed text from the clipboard.

### Pointer

- Mouse buttons stay down for about 55–125 ms.
- Double-clicks leave a gap between clicks and recheck the target before the second press.
- Event timestamps are refreshed at post time so the press and release are measurably separate.

### Focus and browser tabs

Glance's model requests come from the native app, not from Chrome, so they add no task-timer history, tab title or URL. Glance's panels are non-activating and remain out of captures while **Hide from screen capture** is on. When **Outlier-style input** or **Hide from screen capture** is on during a live session, opening **Settings…** or **Task History…** brings the window forward without activating Glance or taking focus from the task page; click the window to use it. Unless you ask Glance to open a site there is no new browser tab. Copying an answer with the bubble's right-click menu still uses the clipboard because you asked for it.

## Quick-hide overlays

Press **⌃⌥⌘H** anywhere to hide or restore all Glance floating overlays at once: the capsule, answer bubble, drawings and pointer. It uses a system-wide Carbon hot key, so it works while another app has focus and does not require Accessibility permission. Opening the task composer restores hidden overlays. The other Glance state, task, answer and guidance are kept while hidden.

## Using it

1. Open **Settings… → Undetectable mode** and turn on either or both options. The earlier bundled `outlierCompatibility` setting migrates automatically to both.
2. Choose **Start Now**. With capture hiding on, the menu-bar icon hides while the session runs.
3. Start the Outlier timer and share the screen when asked. Choosing the Chrome tab or window is extra safe; with entire-screen sharing Glance's windows are left out where supported.
4. Use Glance by voice or with the capsule as usual. Press **⌃⌥⌘H** to hide or restore overlays immediately.
5. Choose **End Session** when finished. The settings stay as you left them.

Typing is intentionally paced, so long passages take longer than in the default mode. Screening tools can still read the text Glance writes and apply their own content checks; these options address the screen-capture, input-rhythm, paste, focus and browser-tab signals only.
