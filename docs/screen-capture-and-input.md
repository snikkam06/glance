# Screen Capture and Input

Glance has two independent options under **Settings → Screen capture & input**: one keeps Glance's windows out of screen shares and recordings where macOS supports it, and one gives synthetic typing and clicks a natural rhythm. You can use either without the other.

## What screen captures and pages can observe

Screen-sharing and recording tools capture whatever is visible on the shared screen, including notifications, overlays and the menu bar. Some take periodic still screenshots, and some record short screen video.

Browser extensions and pages can also observe, while a session is active:

- typing rhythm and entered text;
- when you cut, copy or paste and how much text moved;
- mouse movement, whether the task page has focus and how long you have been idle;
- titles and addresses of other browser tabs you visit;
- installed Chrome extension names and, on tasks that ask, recordings of your voice.

Pages can also see whether keystrokes and clicks look real: instant key release, instant mouse release, text appearing without keyboard events, and modifier keys held without a key are common automation signals.

## Hide from screen capture

Turn on **Hide from screen capture** to keep Glance out of other apps' captures where macOS supports it.

- Every Glance window — the capsule and Visi, the answer bubble, the pointer and annotations, Settings, Task History, the voice-test window and the save sheet — is marked `NSWindow.sharingType = .none`.
- Visi turns into a small ghost, and so does the menu-bar icon, so you can see at a glance that the setting is on. It does not confirm that your capture tool honors the setting.
- Glance watches for windows that appear later, so SwiftUI context menus, popovers, tooltips, menus and sheets are marked when they open. Window notifications catch normal windows, sheets and popovers immediately. Menus are not announced that way, so a short common-run-loop timer runs only while a menu is open and stops when it closes, leaving no polling while Glance is idle.
- Glance's menu-bar icon is hidden while Execute runs and is marked non-shareable when it is visible.
- Turn it off to record Glance yourself.

<img src="assets/visi-ghost.png" width="100%" alt="Visi as a ghost while listening, thinking, working and delighted.">

Apple calls `sharingType = .none` a legacy constant and does not guarantee that every capture path honors it; newer ScreenCaptureKit-based apps can still include the window. The setting is worded this way in the UI. Sharing a single browser tab or window already excludes overlapping windows; entire-screen sharing is the case this setting protects.

### Capture verification

On macOS 27.3, a solid red test window marked `sharingType = .none` was omitted from the display capture, while the same window marked `.readOnly` appeared:

| Capture path | `.readOnly` control | `.none` |
| --- | --- | --- |
| macOS `screencapture -x` still screenshot | red sampled | omitted |
| macOS `screencapture -x -v -V1` video frame | red sampled | omitted |
| ScreenCaptureKit `SCScreenshotManager` full-display capture | red sampled | omitted |

`Scripts/verify-capture-privacy.sh` repeats the still, the video (when `ffmpeg` is available) and the ScreenCaptureKit `SCScreenshotManager` checks on the current Mac. Run it before relying on the setting, and confirm your own call tool as needed: Zoom, Google Meet, Microsoft Teams, OBS and QuickTime Player use the same macOS capture services on current versions but can differ by version or capture mode. At the time of this writing Zoom and QuickTime Player were installed but were not driven through a live call or their recording UI; Meet, Teams and OBS were not installed in the test environment.

## Natural input timing

Turn on **Natural input timing** to make synthetic typing and clicks follow the rhythm of ordinary human input.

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

- In Full Desktop, single clicks, right-clicks and double-clicks in the foreground app move the Mac pointer to the checked target, even when **Use Mac pointer for desktop menus** is off. Hiding Glance’s animated pointer leaves the Mac pointer visible.
- Independent control and clicks directed to background windows keep their existing window-specific routing.
- The pointer glides along a gently varied curve and slows as it reaches the target. At the default speed, planned travel takes 65–220 ms depending on distance. Glance checks the target again before pressing.
- **Pointer speed** ranges from 10% to 200% in 10% steps. The default is 100%. Changes apply to the next glide. At 10%, travel takes ten times as long as at the default speed. At 200%, it takes half as long. Typing, click holds and double-click spacing are independent of this setting.
- Intermediate steps reposition the cursor without sending hover events. Explicit menu hovers and the final move at the click target still send mouse events.
- Mouse buttons stay down for about 55–125 ms.
- Double-clicks leave a gap between clicks and recheck the target before the second press.
- Event timestamps are refreshed at post time so the press and release are measurably separate.

### Focus and browser tabs

Glance's model requests come from the native app, not from Chrome, so they add no task-timer history, tab title or URL. Glance's panels are non-activating and remain out of captures while **Hide from screen capture** is on. When **Natural input timing** or **Hide from screen capture** is on during a live session, opening **Settings…** or **Task History…** brings the window forward without activating Glance or taking focus from the task page; click the window to use it. Unless you ask Glance to open a site there is no new browser tab. Copying an answer with the bubble's right-click menu still uses the clipboard because you asked for it.

## Quick-hide overlays

Press **⌃⌥⌘H** anywhere to hide or restore all Glance floating overlays at once: the capsule, answer bubble, drawings and pointer. It uses a system-wide Carbon hot key, so it works while another app has focus and does not require Accessibility permission. Opening the task composer restores hidden overlays. The other Glance state, task, answer and guidance are kept while hidden.

## Using it

1. Open **Settings… → Screen capture & input** and turn on either or both options. Earlier saved choices migrate automatically to these settings.
2. Choose **Start Now**. With capture hiding on, the menu-bar icon hides while the session runs.
3. Start your session and share the screen when asked. Choosing a single browser tab or window is extra safe; with entire-screen sharing Glance's windows are left out where supported.
4. Use Glance by voice or with the capsule as usual. Press **⌃⌥⌘H** to hide or restore overlays immediately.
5. Choose **End Session** when finished. The settings stay as you left them.

Typing is intentionally paced, so long passages take longer than in the default mode. Screening tools can still read the text Glance writes and apply their own content checks; these options address the screen-capture, input-rhythm, paste, focus and browser-tab signals only.
