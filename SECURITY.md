# Security Policy

After **Start Now**, Glance captures the selected app or your main display and sends real mouse and keyboard input on macOS. Treat it with the same care as any privileged automation tool.

## Reporting a Vulnerability

**Do not publish vulnerability details in a public issue.**

- If GitHub Private Vulnerability Reporting is enabled on this repository, open a private security advisory under the **Security** tab.
- Otherwise, use a private contact listed on the organization or maintainer profile.
- If no private contact is listed, open a public issue asking only for a private contact channel and do not include exploit details, logs, or reproduction steps.

Once you have a private channel, share reproduction steps, the commit SHA, your macOS version, and the expected impact. Never send API keys, private screenshots, or real user logs.

## Release Status

Glance is pre-release. Check the [release notes](https://github.com/snikkam06/glance/releases) for signing information and SHA-256 checksums. You can also build from source on `main`.

## Threat Model and Known Limits

Glance uses defense-in-depth guardrails to reduce accidental or adversarial actions. It is not a hardened OS sandbox.

### macOS Permissions

- **Screen Recording** captures the main display in **Full Desktop**, including notifications and other windows. In **Independent control**, ScreenCaptureKit includes the chosen running app on its temporary display. This can include any of that app’s windows, dialogs and popups there. Planning turns send selected screenshots to your chosen model provider. With OpenAI, a request that starts its context over can also send up to three earlier screenshots of the same task, excluding images taken with a blocked app in front. **Local model** sends the current screenshot only.
- **Independent control** uses a temporary software display on this Mac. Glance starts a child process of its signed executable to hold that display for the session. Accessibility moves the chosen app’s visible movable windows. Glance checks the process for capture, targets, focus, keys and pointer delivery. It does not post system mouse or keyboard events in this mode. The selected app can still change shared files, use the clipboard, launch another app or bring itself forward. Do not rely on this feature for security isolation.
- **Accessibility**: used to inspect UI targets (such as password fields), to compare typed text with the field it went to, and to synthesize input. Revoking it ends Execute; you can do so anytime in **System Settings → Privacy & Security → Accessibility**.
- **Takeover and the talk key** (also Accessibility, no Input Monitoring): an event tap hands every mouse and keyboard event on unchanged and only looks at its kind. Before the first task, the listener must observe one user mouse or keyboard event to confirm it is active. During a task, ordinary mouse movement does not pause execution; only `Esc` pauses it, wherever it is pressed. Clicks, drags, scrolls and other key presses do not. The same listener notices the talk key, Right Command unless you change it, which does not pause a task either. With hands-free off, input is on hold while it is held. Only the kind of input is logged, never keys or positions.
- **Microphone** access is optional. Apple Speech recognizes talk-key and hands-free speech on this Mac. If on-device recognition is unavailable, use typing. The model receives text. Glance never uploads or records microphone audio.
- **What the Mac plays** comes with the Screen Recording permission. While **Hear this Mac** is on and Codex or an OpenAI API key can answer, Execute keeps the last 10 seconds of it in memory, in **Independent control** only that of the chosen app, and drops the rest. Only when the model decides that a task needs sound or video does Glance send a stretch of at most about three minutes to GPT-6.3 Astra at OpenAI, for a video with up to 40 pictures of the screen. That stretch holds everything the Mac played, which can include other people in a call. Glance leaves out its own sound, sends nothing when nothing was audible, and writes no audio to a file. Pictures are left out while secure input is on or a blocked app is in front. Turn it off in Settings.

### Prompt Injection and Untrusted Screen Content

- The same goes for words in a clip. Astra is told to describe them and the task is told that the answer is data, but neither can be relied on.
- Vision models cannot reliably separate user instructions from text shown inside web pages, emails, documents, or chat messages.
- Hardcoded checks block listed apps (script editors, Keychain, password managers, system authentication dialogs), recognized password fields, and the log out and lock screen shortcuts (`cmd+shift+q`, `cmd+opt+shift+q`, `ctrl+cmd+q`). Other key chords are sent as the model asks. Targets and fields that Accessibility cannot read are not refused: Glance clicks and types there without knowing what they are. In an app without Accessibility a password field cannot be recognized unless secure input is on, so Glance may click it or type into it.
- **Terminals are not blocked.** The model can open a terminal and run commands with your account's rights, also when text on the screen misled it into doing so.
- **There is no approval step.** Sending, deleting, buying, dragging and changing System Settings run directly once Execute is on. Nothing local recognizes risky actions.
- Stopping a task by voice or text depends on transcription and on the model's understanding. Input is held locally from the start of speech, but use `Esc` or **Stop** in the menu bar when it must not depend on either.
- **Known limits**: a short time-of-check-to-time-of-use (TOCTOU) gap exists between final pre-click verification and macOS delivering the synthetic `CGEvent`.

### Credentials and Data Boundaries

- A pasted OpenAI or Anthropic API key that passes **Check Model** is saved in your login Keychain as a generic password, readable only while the Mac is unlocked and never synced to other devices, and is filled in again at the next launch. A key that fails the check is not saved. If no key is pasted, Glance falls back to `OPENAI_API_KEY`, or `ANTHROPIC_API_KEY` when **API key** is selected for Claude, from its launch environment (`Scripts/try.sh` explicitly unsets both); that key is never saved. Changing the key, model or speed ends the session. Changing the model keeps the key. **Forget Key** empties the key field, removes the saved key from the Keychain and ends the session, but a key from the launch environment stays available until you quit. Glance writes keys nowhere else and does not claim to erase them securely from memory.
- Through Codex, a question about sound uses the Codex CLI's own ChatGPT sign-in, which Glance does not read. Codex is a coding agent and can have wide rights in its own configuration, so Glance starts it for one unsaved conversation in an empty private folder, without shell, files, network, plugins, MCP servers, hooks, web search or other agents. It checks that the sandbox is read-only before it sends the clip, and ends Codex if anything but text comes back. A later version of Codex could add a tool that this does not yet turn off.
- The optional OpenAI key for **Hear this Mac** has its own Keychain item. Glance saves it once OpenAI confirms that it may use GPT-6.3 Astra, and sends it only with questions about sound. **Forget Key** beside it removes it.
- Glance has no remote telemetry. Local trace logs stay in `~/Library/Logs/SkySteer/` and record timings, action names, counts, fixed reason codes, and the packaged build commit only — never API keys, screenshots, audio, transcripts, or task content.
- **Record Sessions for Review** in the menu bar is off by default. Once turned on it stays on, also after a restart, until you turn it off, and a small red dot marks the orb while a session is open. Recordings are never uploaded. While enabled, subsequent tasks write local review recordings under `~/Library/Logs/SkySteer/recordings/<session>/` (`0700` directories, `0600` files) containing typed or transcribed instructions, the exact JPEG screenshots uploaded per request (about 170 KB each, plus any full-resolution `inspect` crop; an earlier screenshot sent again is the file already saved for it), raw model replies, commands with arguments and outcomes, notes, answers, and `ask_user` questions and replies — never audio, API keys, request headers, or environment variables. Even when typing into a password field is refused, the attempted text remains in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text — do not type or speak passwords while recording is on. Delete recordings at any time by removing session folders or all of `~/Library/Logs/SkySteer/recordings/` (via **Show Recordings in Finder**).
- Requests sent to `api.openai.com` (synthetic model checks, connection warm-up, task turns, and Talk) are governed by OpenAI's data policies. When **Local model** is selected, Glance reads no OpenAI key, opens no OpenAI connection, refuses HTTP redirects, and sends screenshots and instructions directly to the server you chose on `http://127.0.0.1:<port>/v1/chat/completions`; because that server is external to Glance, Glance does not promise that data sent to it stays on your Mac.
