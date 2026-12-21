# Glance

Control your Mac by voice or text. Glance transcribes speech on your Mac and can use your signed-in ChatGPT subscription. During Execute, selected screenshots and text go to your chosen model.

Glance is an independent fork of [Open Voice Cursor](https://github.com/voice-cursor/open-voice-cursor). [Upstream benchmarks](docs/arena.md) cover the original app.

[Download Glance for Apple silicon](https://github.com/snikkam06/glance/releases/tag/v0.1.6) or [build from source](#build-from-source). The v0.1.6 download is signed with Developer ID and notarized by Apple. The notarization ticket is stapled to the app.

### Talk to Visi

After **Start Now**, click the floating face to turn hands-free listening on or off. Hover to type, stop a task or end the session. Right-click to pin the controls or preview expressions and gestures. You can also right-click the face in Settings before starting a session. The [Visi](https://github.com/joshkim456/visi) WebGL renderer runs locally in WebKit and responds to on-device voice levels and task progress. [Renderer build instructions](Support/Visi/README.md).

### The agent pointer

The blue pointer appears beside Visi when a task begins and stays there during keyboard-only work. When the agent sends mouse input, the blue pointer moves to the target. A ripple indicates that the click was sent. The app may still ignore it. The pointer ignores your clicks and is excluded from the model’s screen images. Press **Esc** to pause. macOS **Reduce Motion** skips travel and animated effects.

Glance sends mouse events to the checked window without repositioning your pointer. Keyboard focus, app activation and the desktop are still shared. An inactive window or an app that reads the physical mouse position may ignore these events. If the window cannot be identified or macOS lacks the required window routing support, the action fails without taking over your pointer.

### Live Mode

[Live Mode](docs/live-mode.md) is on by default when using a ChatGPT subscription. While Execute is active, the app watches for screen changes locally and sends selected images and text to the model. Audio stays on the Mac. A short sequence can continue locally when the requested control appears. Open **Live Performance** in Settings to see timings and connection status. End Execute before changing modes.

### Act while speaking

In this fork, **Act while speaking** is on by default in Settings for ChatGPT and API key sessions. Start Now still enables real control. Both the talk key and hands-free mode use Apple on-device speech recognition. Audio stays in memory on the Mac.

Try “Open Safari and go to YouTube and play my latest playlist.” A stable “Open Safari” can launch the browser before you finish speaking. A recognized website can open there while you continue. Short commands such as “Open Notes,” “new tab,” “go back,” “go forward,” and “scroll down” can finish without a model request. The local shortcuts support a limited set of English phrases, applications and fixed HTTPS destinations. Browser shortcuts require a recognized browser in front. Scrolling targets the center of the main display in the active app.

Longer requests can send up to two preliminary screen and text requests per utterance over the model connection. These consume plan or API usage. Their replies can help locate controls on the same screen. They cannot issue input. The final instruction goes to the usual executor with the latest screen and any steps already dispatched. As before, it can click, type, send, purchase or delete without asking again. Use **Esc** to stop. A correction such as “Open Safari, actually Chrome” can switch apps. Actions already sent, including a website visit, cannot be taken back. Turn off **Act while speaking** to wait for final transcripts.

Run the signed app executable with `--check-local-voice` to time recognition of a fixed synthesized sentence. It requires existing Speech Recognition permission and uses no microphone, screen, input events or model requests. A timing of -1 means the phrase or final result was not observed.

### Speed and updates

Choose Standard, Fast or Ultrafast under Connect a Model. Settings reports the last completed response's actual service tier. Orange indicates a mismatch or an unreported tier. Availability depends on the model and your plan. Changing speed ends an active session and requires a new model check. Higher tiers can use more of your allowance.

For consistent local signing, run `git config --local voicecursor.signingIdentity "<Developer ID Application identity hash>"` once in your checkout. Use `Scripts/package.sh` for subsequent builds. A pinned identity that is unavailable stops the build.

## What it can do

Glance is an open-source macOS menu-bar app written in Swift. It uses the screen, mouse and keyboard, so your apps need no plug-ins.

- **Talk or type.** Hold **Right Command** to speak or press it twice for hands-free. Use English, Chinese, Spanish or a mix.
- **Read and answer.** Ask it to summarize a page. It scrolls, takes notes and shows the answer on screen.
- **Change course.** Speak or type a correction while it works. Press **Esc** to take over immediately.

## Get started

1. Unzip the download, move Glance.app to Applications and open it, or [build from source](#build-from-source).
2. Allow **Screen Recording** and **Accessibility**.
3. Choose **Continue with ChatGPT**, grant plan access, select an available model and choose **Check Model**.
4. Choose **Start Now** and bring a blank TextEdit document to the front. Hold **Right Command**, say “Type hello in the document” and let go. If macOS asks for microphone access, allow it and try again. You can also use the keyboard button to type the instruction.

### Build from source

```sh
git clone https://github.com/snikkam06/glance.git
cd glance
Scripts/try.sh
```

You need macOS 14+ and Swift 5.10+ (available with Xcode Command Line Tools). The script builds, signs and opens the app.

## Safety and privacy

Glance controls your Mac without asking before each step. Stay nearby and press **Esc** to pause immediately. It blocks password managers and recognized password fields. It can run terminal commands as you.

Screenshots and instructions go to your model. Voice recognition runs locally. Logs stay on your Mac. [Privacy, cost and safety](docs/privacy-and-safety.md) · [Security policy](SECURITY.md)

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
