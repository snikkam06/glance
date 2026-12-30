# Setup, Permissions, and Troubleshooting

This guide covers the first task, using a local model, voice and controls, known limits, keeping macOS permissions across rebuilds, troubleshooting permission or model-check errors, and exporting single-task diagnostics. What is sent to your chosen provider and what a task may do by itself is in [Privacy, cost and safety](privacy-and-safety.md).

## First task

Choose **ChatGPT** to use a supported subscription with usage sharing enabled. **API key** uses separate API billing. You can also [use a local model](#use-a-local-model) for typed tasks. Model checks and warm-up requests use synthetic images and can count toward your plan or API usage.

**Execute controls your Mac for real and does not ask before each step.** A step can send, delete or buy something. Start with a blank document and hide private windows and notifications. These steps use **Full Desktop**, which sends a screenshot of your main display to your chosen provider on each planning turn. You can also [work in one app](#work-in-one-app).

1. Under **Allow Mac Access**, choose **Allow** for **Screen Recording** and **Accessibility**, before pasting your key. macOS may ask to quit and reopen Glance, which clears a pasted key that has not been checked yet.
2. Choose **Continue with ChatGPT** and sign in, or enter the credentials for your chosen provider. Choose **Check Model** if shown.
3. Read the lines above **Start Now** and choose **Start Now**. Click Visi to start hands-free listening. Click again to turn it off. Hover over the face for the keyboard, microphone, Stop and End Session buttons. Right-click the face to pin or unpin the controls. The microphone stays closed until you turn it on. Move the mouse or press a key once, so Glance knows it can notice you.
4. Bring a blank TextEdit document to the front on your main display and choose the keyboard button, **Type a task**, on the capsule.
5. Enter `Type hello in the document.` and press Return or click the Send arrow.

Choose **End Session**, the ✕ button on the capsule, to turn Execute off and stop screen capture, or **Quit Glance** to exit. Glance never starts Execute by itself: after a changed key, model, reasoning effort or permission, or an ended session, you start it again with **Start Now** on the capsule, which stays on screen, or in **Settings…**.

## Work in one app

1. Open the app you want Glance to use. Leave its windows visible on the current desktop. Exit full screen and unminimize the window you need.
2. In **Settings**, finish **Check Model**. Under **Work in → Independent control**, choose the running app. If two copies share a name, their process numbers distinguish them.
3. Choose **Start Now**. Glance creates a temporary display on this Mac, moves the app’s visible movable windows there and captures that app. Switch to a different app for your own work. Move your mouse or press a key once before giving the first instruction.
4. Give Glance a task. Open **Settings → App preview** for a read-only view. **Esc** pauses a task even while you are working elsewhere. **Stop** ends the task and leaves the session open.
5. Choose **End Session** to stop capture and return the windows. Choose **Full Desktop** before starting again if your task needs several apps. Each launch starts with Full Desktop selected.

Independent control uses one running process. Use menus inside its windows. The system menu bar, separate helper apps, cross-app navigation and windows on other Spaces are outside its scope. If the selected app quits or is hidden, the session ends. Some apps require actual foreground focus or read the physical cursor. Native menus can dismiss when you click elsewhere. An unavailable display or window prevents independent control from starting. Glance never switches to desktop input to complete the task.

### Building from source

The three commands are in the [README](../README.md#build-from-source). Building from source needs **macOS 14+** with **Swift 5.10+**. It has been built and tested with Swift 6.3 and 6.4 (Xcode 26 and 27); older versions are untested. Install Xcode Command Line Tools with `xcode-select --install` if needed.

`CODESIGN_IDENTITY=-` uses ad-hoc signing so the build does not pick up an existing signing certificate from your keychain. The script builds, signs, verifies, and opens `dist/try/Glance.app` with `OPENAI_API_KEY` cleared from the launch environment. Look for the wave icon in the menu bar. If Glance is already running, choose **Quit Glance** first. To keep permissions across rebuilds with a personal local certificate, see [Keeping permissions across rebuilds](#keeping-permissions-across-rebuilds).

## Voice and controls

**To speak a task**, hold **Right Command**, speak, and let go. The microphone is open only while you hold the key, and letting go ends the sentence. The first time, macOS asks for microphone access: allow it, then hold the key again. A tap does nothing, and Right Command still works in shortcuts, which drop what you were saying.

For **hands-free**, click Visi, press Right Command twice, choose the microphone button or choose **Talk** in the menu bar. Do the same again to turn it off. Each session starts with hands-free off.

Visi nods with your voice while **Listening**. In hands-free mode the lower status label disappears. A small microphone badge shows when the microphone is on, and the controls follow the colors of the face. Questions, important notices and recovery actions still appear. Check the last response’s speed in Settings. Apple Speech transcribes on this Mac. If recognition fails or microphone access is denied, click Visi to type. Use the microphone button to retry voice. With **Act while speaking** enabled, stable navigation can start early and partial text and selected screenshots may go to OpenAI. Audio stays on this Mac.

In **Full Desktop** with ChatGPT and Live Mode, try a complete request like “Open Notes”. Glance can launch supported destinations locally after Send or the final transcript even with **Act while speaking** off. See [Live Performance](live-mode.md#measurements) for the time to first action.

During Execute, Visi follows the pointer, looks toward upcoming clicks and glances at the typing field when Accessibility can locate it. Speaking brings its attention back to you. The face stays visible during long actions. Visi varies its gestures, reacts to corrections and retries, and gradually settles back to its resting mood. Stop or End Session resets that mood.

On ordinary OpenAI task turns, the model can suggest one expression and an optional gesture within its reply. This adds no separate request. The suggestion cannot issue commands. Visi also reacts locally when the model sends no suggestion. An open text answer uses the speaking animation without playing sound. Right-click the face in Settings or on the floating panel to try **Preview Expression** or **Preview Gesture**. A preview lasts four seconds or until activity changes. Hover for details. With **Reduce Motion** on, each state keeps a still image and a text label. Use **Esc** to pause immediately.

If another app already uses Right Command, choose **Change** next to **Talk Key** in **Settings…** and press the key you want: the right Command, Option, Control or Shift, or the left Option or Control. It works at once and is remembered.

The task, the microphone and the session end separately:

| To do this | Use this |
| --- | --- |
| Take over | Press **Esc**. Input stops at once and the task pauses with what it has done. Clicking, dragging, scrolling, typing in another app and moving the mouse do not pause it. **Esc** also drops a sentence you are still saying. |
| Go on after taking over | **Continue**. Glance looks at the screen as it is now and does not repeat what it already sent. |
| Add to or correct a task | The keyboard button, now **Add to task**, pauses it while you type. Or hold **Right Command** and say it. |
| Stop a task by button | Choose the square Stop button next to Visi or **Stop** in the menu bar. This leaves the session and microphone settings alone. |
| Stop a task by voice or text | Say or type it in your own words. Input pauses as soon as you start speaking. Ending the task takes a reply from the model, which tells stopping the work from pressing a Cancel button. Use **Esc** or **Stop** when it must not depend on that. |
| Turn hands-free off | The microphone button, Right Command twice or **Stop Talking** in the menu bar. Use **Stop** separately to end a running task. |
| Turn Execute off | **End Session**. |
| Try faster replies | With GPT-6.1 Terra, set [**Effort**](setup.md#reasoning-effort) under **Connect a Model** in **Settings…** to `none`. It skips reasoning and may make more mistakes. |

Ask about what is on the screen, such as "Summarize this page", and the answer appears in a bubble next to what it is about, or under the capsule when it is about nothing on the screen. Long answers scroll, and right-click copies. Glance takes notes as it scrolls through a long page and answers from them. The bubble stays until you close it with the button that appears when you point at it, the next task begins or the session ends.

**Done** means that a picture taken after the last step, or the text field itself, showed the result. Otherwise the status under the capsule says **No Action**, **Unconfirmed**, **Question**, or **Failed** and why. When Glance is stuck or cannot confirm a result, it usually [tries again by itself](live-mode.md#going-on-without-you) first. Hover over **Unconfirmed** to see the explanation and **Continue**. Only **Done** goes away by itself, after 2 seconds. The final look only looks: it never sends input.

## Pointing and drawing

In **Full Desktop** with ChatGPT, ask about something visible on the main display. Try “Point to the Share button without clicking it” or “Highlight the total and draw an arrow to the tax amount.” The cursor flies to the first target and returns after three seconds. The answer can include up to five marks. Rings, highlights, arrows and lines can have short labels. A sketch can connect up to 24 points. The graphics let clicks through and leave the document unchanged. Execute is still active and can send real input for other commands.

For a rotatable illustration, try “Show a rocket in 3D and label the parts.” Drag the model in the answer card to rotate it and click a part to see its label. These are schematic illustrations assembled locally from up to 16 boxes, ellipsoids, cylinders and cones. No external model files, photos or scripts are loaded.

Close the answer to clear its marks. A new task, switching apps or Spaces, or **End Session** clears the desktop marks too. Glance uses the existing capture on this Mac to follow individual targets while the answer is open. It sends no extra images for tracking. Rapid scrolling, repeated patterns, layout changes or lost targets can make marks disappear or shift. Ask again on the new view. Independent control and the local model do not show these overlays.

Turn off **Settings → Pointer animation** to remove the animated Glance pointer during Execute. The Mac pointer, click targets and drawings are unchanged. Turning animation back on restores it for the next action.

With animation on, enable **Settings → Work in → Follow my pointer between tasks** before starting Full Desktop for a companion between tasks. Following is off by default. macOS **Reduce Motion** skips cursor travel and shows the finished drawings immediately.

## Known limits

- **Hands-free hears the room.** With music, a video or other people talking nearby, it can still take their words for an instruction; use the talk key there.
- **A keychain prompt after each rebuild.** A build signed without an Apple team identity, as with `CODESIGN_IDENTITY=-`, counts as a new app to the keychain. Once you have saved a key, macOS asks for your login keychain password at the first launch after a rebuild, and Glance shows no window until you answer. **Always Allow** stops the prompt for that build.
- **Voice requires on-device recognition.** If Apple Speech cannot transcribe on this Mac, use **Type a task**. Your voice stays on the Mac.

## Everyday controls

- **Start another task:** Choose **Type a Task** from the floating panel or the menu-bar wave icon, or reopen Glance from Finder or Spotlight. During a session, reopening Glance jumps straight to the task field when no task is running and hands-free is off.
- **Close the input field without losing text:** Press **Esc** to close the task field while keeping your draft.
- **Settings and session lifecycle:** **Settings…** stays in the menu bar. Choose **End Session** on the capsule or in **Settings…** to stop screen capture. The capsule stays, with **Start Now** to begin again. **Stop** in the menu bar interrupts an active task while keeping the session open.
- **Pause, continue, stop:** See [Voice and controls](#voice-and-controls) for what each control ends and what it keeps.

## Use Gemini through Antigravity

**Experimental and opt-in.** ChatGPT remains the default. Glance remembers the provider you select.

1. Install the [Antigravity CLI](https://antigravity.google/docs/cli/) with ACP support. Glance looks for `agy` in `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`.
2. Run `agy acp --login` in Terminal. Choose the personal Google account with your subscription. Check your active account and quota in Antigravity. Glance relies on the CLI's cached sign-in and cannot verify your plan. It supplies no API keys.
3. In **Connect a Model**, select **Gemini**. Choose a **Model** and **Thinking** level from the options Antigravity reports for your account. Click the refresh arrow to reload the list. Glance remembers both choices separately from ChatGPT. Click **Check Model** after changing either choice. This uses quota to test a synthetic image. If sign-in expires, repeat step 2.
4. Review the disclosure before **Start Now**. Switch back to **OpenAI → ChatGPT** to use your existing ChatGPT settings.

Apple Speech transcribes audio on this Mac. Gemini receives text and selected images through Google Antigravity. With **Act while speaking** on, that includes partial text and up to two screenshots before you finish a sentence. **Antigravity may save conversations and screenshots locally even when Glance recording is off.** Manage that history separately with [Antigravity conversations](https://antigravity.google/docs/cli/conversations/). Review your global CLI hooks before use because [ACP can run configured hooks](https://antigravity.google/docs/ide/extensions/acp/).

**Start Now** opens one ACP process and keeps it until **End Session**. It uses a custom agent with no tools and rejects permission requests. Each complete command line goes through the usual input checks as it arrives. Each request starts a fresh conversation in that process and carries the text of the task, its notes and up to three earlier screens. Antigravity often answers seconds later when a conversation goes on. If the process ends, Glance starts it again.

[Live Mode](live-mode.md) and **Act while speaking** work as with ChatGPT. Voice previews have a second process with read-only instructions, which uses about 200 MB of memory while **Act while speaking** is on. [Adaptive reasoning](live-mode.md#adaptive-reasoning), speed tiers and thinking level None are unavailable with Gemini.

## Use Claude through Claude Code

**Experimental and opt-in.** ChatGPT remains the default. Glance remembers the provider you select.

1. Install [Claude Code](https://code.claude.com/docs/en/setup). Glance looks for `claude` in `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`.
2. Run `claude auth login` in Terminal and sign in with your Claude plan. Sign-in happens entirely between you and Claude Code. Glance has no Claude sign-in of its own and never reads, stores or passes on your credentials.
3. In **Connect a Model**, select **Claude** and leave billing on **Plan**. Choose a **Model** and **Effort** from the options Claude Code reports for your account. Loading that list sends no prompt. Click **Check Model** after changing either choice. This uses your plan to test a synthetic image.
4. Review the disclosure before **Start Now**. Switch back to **OpenAI → ChatGPT** to use your existing ChatGPT settings.

**Plan never uses an API key.** Glance starts Claude Code without your shell's environment, so an `ANTHROPIC_API_KEY` set there is not used. Before sending anything it asks Claude Code who is signed in, and stops if the answer is an API key, a cloud provider or nobody. If Claude rejects an expired sign-in, repeat step 2. `claude auth status` can still say that you are signed in when that happens.

Apple Speech transcribes audio on this Mac. Claude receives text and selected images. With **Act while speaking** on, that includes partial text and up to two screenshots before you finish a sentence. Claude Code runs without tools, without your settings, hooks, plugins, memory files and MCP servers, and is told to save no conversation. Its replies go through the usual input checks as they arrive.

Each task has a Claude Code process of its own, so follow-up requests send only what is new. A second process waits in reserve for a correction or the next task, and **Act while speaking** keeps one more. Each uses about 200 MB of memory until **End Session**. [Live Mode](live-mode.md) works as with ChatGPT. [Adaptive reasoning](live-mode.md#adaptive-reasoning), speed tiers and effort None are unavailable with Claude.

Anthropic's [terms for Claude Code](https://code.claude.com/docs/en/legal-and-compliance) let you sign in to the unmodified CLI with your own plan, and ask developers to use API keys for products they build. They do not name apps that start your own CLI, as Glance does. Read them before you rely on this or offer it to others.

## Use Claude with an API key

**Opt-in and billed separately.** This does not use a Claude plan and does not need Claude Code.

1. Create a key in the [Claude Console](https://platform.claude.com/settings/keys).
2. In **Connect a Model**, select **Claude**, then **API key**. Paste the key and choose a **Model** and **Effort**. Glance starts with Claude Opus 5.6 at Low.
3. Click **Check Model**. It sends a synthetic image and is billed to the key. A key that passes is saved in your Keychain, apart from the OpenAI one. **Forget Key** removes it.

If no key is pasted, Glance uses `ANTHROPIC_API_KEY` from its launch environment and never saves it. Both are read only while **API key** is selected for Claude. Glance never switches between the plan and the key by itself, also not when one of them fails.

The key works like the plan: the same instructions, messages, memory of earlier screens, limits, **Act while speaking** and [Live Mode](live-mode.md). Only the sign-in, the billing and the way requests travel differ. Requests go straight to `api.anthropic.com`. Each one repeats the conversation of the task so far, up to 12 pictures, and Anthropic's prompt cache answers for the repeated part at a lower price. Previews and the extra requests of Live Mode are billed too. Turn either off to send less. [Adaptive reasoning](live-mode.md#adaptive-reasoning), speed tiers and warm-up requests are not available with Claude. Claude Opus 5.6 and Fable 5.2 need an account that lets Anthropic keep requests for 30 days. Others are turned away with error 400.

## Use a local model

**Experimental.** Typed instructions only; voice is off with a local model even if an OpenAI key is saved. Tested with `mlx-vlm` 0.8.5 serving `mlx-community/Qwen3-VL-4B-Instruct-4bit` on a 24 GB Apple M5, where it passes a 10-target click test in 22 s but fails tasks that need planning several steps.

Glance can talk to a local server on this Mac that speaks the OpenAI-compatible streaming Chat Completions API (`POST http://127.0.0.1:<port>/v1/chat/completions`), such as `mlx-vlm`, LM Studio, Ollama, or llama.cpp. Screenshots and instructions are sent directly to the local server you chose on this Mac; Glance never reads an OpenAI key or connects to OpenAI while **Local model** is selected. Because the local server is outside Glance, what that server logs or forwards is controlled by how you configure it.

1. Start an OpenAI-compatible Chat Completions server on `127.0.0.1` with a vision-capable model loaded, for example:

```sh
python -m mlx_vlm.server --model <model> --host 127.0.0.1 --port 8080
```

2. Open **Settings…**, expand **Connect a Model**, and select **Local model**.
3. Enter the server **port** (default `8080`) and the exact **model** name your server expects. No API key is needed or sent.
4. Choose **Check Model** (this sends a synthetic test image to your local server with a 300-second timeout and automatically finds whether the model answers in image pixels or 0–1000 coordinates), then choose **Start Now**.

With **Local model**, tasks are typing-only, send only the current screenshot, run one command per turn (`click`, `key`, `type`, `wait`, `done`, `finish`, `ask_user`, `cancel_current_task`), skip warm-up requests, and stop after 40 turns.

For scripted runs, set these defaults before launch (**Check Model** is still needed after each launch):

```sh
defaults write io.github.withalignai.skysteer provider local
defaults write io.github.withalignai.skysteer localPort -int 8080
defaults write io.github.withalignai.skysteer localModel my-vision-model
```

## Reasoning effort

For ChatGPT sessions, turn on [**Adaptive reasoning**](live-mode.md#adaptive-reasoning) in Settings before starting Execute to let the model raise effort for planning, review and recovery. Leave it off to keep the previous behavior. The switch is independent of Live Mode.

Set **Effort** under **Connect a Model** (with **OpenAI** selected) in **Settings…** to choose how much the model reasons during tasks. The setting changes one request field, `reasoning.effort`, and the picker shows the values that field takes. It offers only the values the chosen model's [OpenAI model page](https://developers.openai.com/api/docs/models) lists:

| Model | Efforts |
| --- | --- |
| GPT-6.1 Terra (`gpt-6.1-terra`) | `none`, `low`, `medium`, `high`, `xhigh`, `max` |
| GPT-6.2 Sol (`gpt-6.2-sol`) | `low`, `medium`, `high`, `xhigh`, `max` |
| GPT-6.3 Astra (`gpt-6.3-astra`) | `low`, `medium`, `high`, `xhigh`, `max` |
| A model typed under **Other…** | `none`, `low` |

`low` is the default. `none` skips reasoning and may make more mistakes on complex tasks; Sol and Astra reject it. Higher values are slower and more careful.

The model and effort you choose are remembered for the next launch; the key stays in the Keychain. For scripted runs, set them before launch; **Check Model** is still needed after each launch:

```sh
defaults write io.github.withalignai.skysteer model gpt-6.3-astra
defaults write io.github.withalignai.skysteer effort medium
```

Only tasks use this setting. **Check Model** and warm-up requests always send `low`, so passing **Check Model** does not show that a typed model supports `none`. The service tier, screenshot quality, context, and every safety check stay the same.

Once **Check Model** passes, the step folds to the model and effort, such as `GPT-6.1 Terra · low`; open it to change them. Switching ends a running session, so choose **Start Now** again. If **Check Model** already passed for the same key and model, the result still counts. Changing the model returns to `low`.

## Keeping permissions across rebuilds

Quickstart passes `CODESIGN_IDENTITY=-` (ad-hoc signing) so local builds do not automatically sign with an existing `Apple Development` or `Developer ID Application` certificate in your keychain (such as a work or company certificate). Because ad-hoc signing changes the bundle’s code hash on every rebuild, macOS may ask for Privacy & Security permissions again after you rebuild.

If you want macOS to keep permissions across rebuilds without touching a company certificate, create a personal local self-signed Code Signing certificate and pass it explicitly:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate…**.
2. Set **Name** to `SkySteer Local Development`.
3. Set **Identity Type** to **Self Signed Root** and **Certificate Type** to **Code Signing**.
4. Build and launch with:

```sh
CODESIGN_IDENTITY="SkySteer Local Development" Scripts/try.sh
```

- When switching from ad-hoc signing to a certificate for the first time, remove the old Glance entry in **System Settings → Privacy & Security** and grant permissions once more. Subsequent rebuilds with that certificate keep them.
- Note: if you run `Scripts/try.sh` or `Scripts/package.sh` with `CODESIGN_IDENTITY` unset, packaging auto-detects the first valid **SkySteer Local Development**, **Apple Development**, or **Developer ID Application** certificate in your keychain before falling back to ad-hoc signing (`-`). Keep `CODESIGN_IDENTITY=-` (or your personal `SkySteer Local Development` name) when you do not want auto-detection.

## Troubleshooting permissions

Open **System Settings → Privacy & Security** and check the entry for the Glance bundle you built (for `Scripts/try.sh`, that is `dist/try/Glance.app`). If macOS asks for a restart, quit and reopen Glance, then check the permission again.

| Permission | Symptom | What to do |
| --- | --- | --- |
| **Screen Recording** *(Screen & System Audio Recording on some Macs)* | Execute cannot start | Allow Glance to capture the display, then retry **Start Now**. If it is already enabled, quit and reopen Glance. |
| **Accessibility** | Execute cannot start, or a task stops because Glance has not seen your mouse or keyboard | Enable Glance in **Accessibility**, then retry **Start Now**. After **Start Now**, move the mouse or press a key once before the first task. |
| **Microphone** | Holding the talk key or hands-free does nothing | Allow Glance in **Microphone**, check the selected sound input, or use **Type a Task**. |

Turning Screen Recording or Accessibility off ends Execute. Turning it on again does not start it: choose **Start Now**.

## Check Model and Gatekeeper

`Scripts/try.sh` ignores your shell’s `OPENAI_API_KEY`. If you launch Glance another way and it inherits that variable, Glance can use it when the key field is empty. **Forget Key** ends the session, clears the pasted key and removes it from the Keychain, where Glance saves a key once it passes **Check Model**. To remove an inherited key, quit and reopen the app without that variable.

- **Check Model fails:** For OpenAI, verify billing, access to the selected image-capable model (default `gpt-6.1-terra`), and the key pasted in the app; if your account does not have access to the default model, open **Connect a Model** in **Settings…** and enter another image-capable OpenAI model. For a local model, make sure the server is running on `127.0.0.1` at the configured port with the named vision model loaded.
- **macOS blocks a copied app:** Build from a checkout you trust on your own Mac instead of copying an unsigned or ad-hoc bundle from elsewhere. Keep Gatekeeper enabled.

## Task History and diagnostics

Choose **Task History…** from the menu-bar wave icon to inspect recent tasks. Each row shows the date, duration, time to first real input, and how the task ended. Open a row to inspect its step timeline. Tasks from older versions may still show previews and approvals.

To report a slow or failed task, choose **Export This Task…** and attach the exported file yourself. The export contains that single task only.

Local trace logs live in `~/Library/Logs/SkySteer/` and are never uploaded. They record timings, action names, counts, fixed reason codes, and the packaged build revision only — never API keys, screenshots, audio, transcripts, or task text.

### Session recordings for review

To review what a task saw and did, turn on **Record Sessions for Review** in the menu bar. It is off by default, stays on across restarts once you turn it on, until you turn it off, and never uploads anything. While it is on, a small red dot marks Visi during a session. Turning it on affects only subsequent sessions or tasks; turning it off lets events already queued finish writing and records nothing new after that.

- **Location and permissions:** Each recorded session creates a `0700` folder at `~/Library/Logs/SkySteer/recordings/<session>/` with `0600` files.
- **What is saved:** `meta.json` (build revision, model, and matching trace filename), `events.jsonl` (typed or final spoken instructions, mid-task additions, requests, raw `model_reply` entries with every received line in `lines`/`text`, `processed_lines`, `stream_complete`, and optional `cancelled`/`failure`, `line_rejected` entries, commands with full arguments and outcomes, notes, answers, `ask_user` questions and replies, and task outcomes), and the exact JPEG bytes uploaded on each request (plus any full-resolution `inspect` crop). Earlier screenshots that a request sends again are files already saved with the request that first sent them. Audio, API keys, request headers, and environment variables are never recorded.
- **Passwords:** Even when typing into a password field is refused, the attempted text stays in `command.args.text` and `model_reply`, and any password you speak or type yourself stays in the recorded instruction text. Do not enter or speak passwords while recording is on.
- **Disk space:** Roughly 170 KB per model request (one JPEG per request), plus a small JSONL log.
- **How to delete:** Choose **Show Recordings in Finder** from the menu bar and delete individual session folders or the entire `recordings` folder.

## Building with an AI coding agent

If you want a coding agent to build `dist/try/Glance.app` without launching it or touching keys or permissions, have it follow [AGENTS.md](../AGENTS.md#when-someone-asks-you-to-install), or paste this into an agent with access to the checked-out repository. Keep your API key out of chat.

```text
In this Glance checkout, check macOS and Swift first. Read
Scripts/try.sh and Scripts/package.sh. Stop if this is an old checkout,
Glance is running, or the output would replace an existing app.
Build only with:
  unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
  CODESIGN_IDENTITY=- Scripts/package.sh --skip-cli --out "$PWD/dist/try"
Report the verified app path and explain how I can open it. Do not
launch anything, request or read keys, grant permissions, change
security settings, or start Execute.
```
