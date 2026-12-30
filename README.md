<p align="center">
  <img src="docs/assets/glance.png" width="100%" alt="Glance — Control your Mac with your voice. Open source for macOS.">
</p>

<p align="center">
  <strong><a href="https://github.com/snikkam06/glance/releases/download/v0.1.6/Glance-0.1.6-arm64.zip">Download Glance for Mac ↓</a></strong> &nbsp; · &nbsp;
  <a href="#your-first-task">Quick start</a> &nbsp; · &nbsp;
  <a href="https://github.com/snikkam06/glance/releases/tag/v0.1.6">Release notes</a> &nbsp; · &nbsp;
  <a href="#build-from-source">Build from source</a>
</p>
<p align="center">
  <sub>Apple silicon &nbsp; · &nbsp; macOS 14+ &nbsp; · &nbsp; Apple notarized &nbsp; · &nbsp; <a href="LICENSE">MIT license</a></sub>
</p>

**Glance is an open-source Mac assistant that can see your screen, click, type, and follow spoken corrections.** It lives in your menu bar and works across apps without plug-ins. Connect a supported ChatGPT subscription to get started without a separate API key.

Your voice stays on your Mac. Glance sends selected screenshots and text to your chosen model during a task.

## Try saying this

> “Open Notes and make a packing list for a weekend in Yosemite.”

Glance can open Notes while you’re still speaking. Once you finish, it uses the screen to work out where to type. Change your mind? Follow up while the task is still fresh.

> “Actually, make it a winter trip and split the list into clothing and gear.”

Glance keeps the recent request, screen context, and actions in mind so you can skip repeating the setup. A correction can redirect pending work. It can’t undo a click or keystroke already sent.

| When you’re… | Try saying… |
| --- | --- |
| Reading a long article | “Scroll through this page and summarize the author’s three main points.” |
| Comparing options | “Which of these plans includes offline access? Show me where it says that.” |
| Editing a draft | “Make the selected paragraph shorter and keep the dates.” |
| Working across apps | “Copy the headings from this page into a new TextEdit document.” |

## Meet Visi

<img src="docs/assets/meet-visi.png" width="100%" alt="Four expressions rendered by Visi, from listening and thinking to working and delighted.">

Visi is the floating face that reacts to your voice and follows the task. Click to toggle hands-free listening, hover for controls, or right-click to preview expressions and pin the controls.

**Keep using your Mac.** Open **Settings → Work in** after the model check. Under **Independent control**, choose an open app, then choose **Start Now**. Glance moves its visible windows to a temporary display on this Mac. Work in a different app while Glance uses the selected app’s controls. **End Session** brings the windows back. [Setup and limits](docs/setup.md#work-in-one-app)

**Full Desktop** is the default. It shares keyboard focus and can move the Mac pointer for menus. A blue ripple means Glance sent a click. The app can still ignore it. Press **Esc** to pause.

| Control | What it does |
| --- | --- |
| Hold <kbd>Right ⌘</kbd> | Speak one instruction. Release to finish. |
| Double-tap <kbd>Right ⌘</kbd> | Toggle hands-free listening. |
| Hover over Visi → **Keyboard** | Type a request or correction. |
| <kbd>Esc</kbd> | Pause the current task. Choose **Continue** to resume. |
| **Stop** | Cancel the task and clear its context. |
| **End Session** | End Execute and stop screen capture. |

## Your first task

1. **Install.** [Download the ZIP](https://github.com/snikkam06/glance/releases/download/v0.1.6/Glance-0.1.6-arm64.zip), unzip it, and drag **Glance.app** to Applications. Version 0.1.6 is Developer ID signed and includes Apple’s notarization ticket.
2. **Allow access.** Open Glance and grant Screen Recording and Accessibility. For voice, allow Microphone and Speech Recognition when prompted. You can also type.
3. **Connect.** Choose **Continue with ChatGPT**, grant plan access, pick a model, and choose **Check Model**. Requests and previews count toward your plan usage.
4. **Try it in TextEdit.** Hide private windows and open a blank document. Choose **Start Now**, bring the document to the front, then hold <kbd>Right ⌘</kbd> and say “Type hello from Glance.” Release the key.

> [!WARNING]
> **Start Now gives Glance real control of your Mac.** It can send messages, delete files, make purchases, or run terminal commands without asking before each step. Stay nearby and press **Esc** to pause. Glance blocks known password managers and recognized password fields, but some apps don’t expose sensitive fields to macOS.

[Setup and troubleshooting](docs/setup.md) · [Privacy, cost and safety](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

## How it works

**Ask Glance to point or draw.** In Full Desktop with ChatGPT, try “Circle the export button and highlight the format menu.” Glance can point with its animated cursor and draw [temporary, click-through annotations](docs/setup.md#pointing-and-drawing) that follow the page as you scroll. Ask for a 3D diagram to rotate it and select its parts in the answer card.

**Live Mode** watches the chosen app or your main display locally at up to 30 frames per second during Execute. Glance can wait for a button or field to appear before continuing. Only selected images and text go to the model. There’s no continuous video upload. [Inside Live Mode →](docs/live-mode.md)

**Act while speaking** lets familiar navigation commands like “Open Safari” or “Go back” start early. Longer requests can send up to two read-only previews as you speak. Switch this off in Settings if you prefer Glance to wait until you finish.

**Screen capture & input** options in Settings can keep Glance's windows and menu-bar icon out of screen shares where supported and give synthetic typing and clicks natural, human-like pauses without using the clipboard. Press <kbd>⌃</kbd><kbd>⌥</kbd><kbd>⌘</kbd><kbd>H</kbd> anywhere to hide or restore all overlays. [How it works →](docs/screen-capture-and-input.md)

**Hear this Mac** is for the rare task that needs sound or video. Your model can then have GPT-6.3 Astra listen to what the Mac plays and answer a question about it. It uses your ChatGPT plan through Codex CLI, or an OpenAI API key. Your microphone is never sent. [How it works →](docs/live-mode.md#sound-and-video)

**On-device speech** uses Apple Speech for both push-to-talk and hands-free listening. If on-device recognition is unavailable, use typing. Optional local session recordings can contain screenshots and task content and are off by default.

<details>
<summary><strong>Model options, speed and diagnostics</strong></summary>

ChatGPT is the default. You can also choose [Gemini through Antigravity](docs/setup.md#use-gemini-through-antigravity), [Claude through Claude Code](docs/setup.md#use-claude-through-claude-code), an explicitly selected separately billed OpenAI or [Anthropic](docs/setup.md#use-claude-with-an-api-key) API key, or a [local model for typed tasks](docs/setup.md#use-a-local-model).

For OpenAI, choose Standard, Fast or Ultrafast under **Connect a Model**. Settings shows the service tier actually returned. Orange means a mismatch or an unreported tier. Availability and usage depend on your model and plan. Changing speed ends the session and requires a new model check.

Open [**Live Performance**](docs/live-mode.md#measurements) to see time to first action, model output time and connection status. To time recognition with a synthesized sentence, run the signed app executable with `--check-local-voice`. `--compare-voice` counts the mistakes of each on-device recognizer on synthesized commands. Both need existing Speech Recognition permission and use no microphone, screen, input events or model requests. A timing of -1 means the phrase or final result wasn’t observed. `--test-my-voice` opens a window that uses the microphone to do the same with your own voice, and saves nothing.

</details>

<details>
<summary><strong>Pointer compatibility and accessibility</strong></summary>

In **Full Desktop**, **Work in → Use Mac pointer for desktop menus** is on by default. Glance checks which foreground window macOS would click before moving the pointer to hover, open menus or select a row. The pointer stays at the target. Turning off the setting still leaves keyboard focus shared. For separate mouse and keyboard input, select an app under **Independent control**. The blue pointer is excluded from model screenshots. Enable **Reduce Motion** in macOS to skip travel and animated effects.

</details>

## Build from source

You’ll need macOS 14 or later and Swift 5.10 or newer. The trial script builds, signs, and opens the menu-bar app. Quit any running copy first.

```sh
git clone https://github.com/snikkam06/glance.git
cd glance
Scripts/try.sh
```

For consistent local signing, set `git config --local voicecursor.signingIdentity "<Developer ID Application identity hash>"` before building. A pinned identity that’s unavailable stops the build.

[Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [Report a bug](https://github.com/snikkam06/glance/issues/new/choose)

## Credits

Glance is an independent fork of [Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor). The [upstream benchmarks](docs/arena.md) describe the original app. The animated companion uses [Visi](https://github.com/joshkim456/visi), rendered locally in WebKit. [Renderer build instructions](Support/Visi/README.md) · [Visi license](Support/Assets/Visi-LICENSE.txt)

The cursor’s flight, pointing and following behavior adapts [Clicky’s public overlay](https://github.com/farzaa/clicky/blob/e71105ce091d71dff4d89cf5d8d37ea1df460961/leanring-buddy/OverlayWindow.swift) by Farza. [Clicky MIT license](Support/Assets/Clicky-LICENSE.txt)
