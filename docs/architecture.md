# Architecture and Task Flow

Glance is a native Swift macOS menu-bar app built around `LiveBrain`, OpenAI Responses and Apple on-device speech recognition. Typed tasks can also use a local Chat Completions server. The app uses Apple frameworks and the Swift standard library.

## How a task runs

```mermaid
flowchart TD
    T["Type a Task"] --> C["Task and recent context"]
    V["Talk"] -->|local audio| R["Apple Speech on this Mac"]
    R -->|final text| C
    R -->|stable navigation when enabled| N["Restricted local navigation"]
    C -->|eligible standalone launch| N
    M["Main display or selected app"] -->|local frames| F["ScreenCaptureKit"]
    F -->|selected images| P["Task model"]
    C -->|model needed| P
    P -->|streamed text| L["Parse one action line"]
    L --> G["Check target and local policy"]
    N --> G
    F -->|latest pixels| G
    G -->|rejected| C
    G -->|passed| B["Check task is still active"]
    S["Stop, takeover or new words"] -->|cancel| B
    B -->|active| E["macOS input"]
    E --> M
```

### Streaming and pre-click verification

- `LiveBrain` reads complete action lines as they stream from the OpenAI Responses API. Turns within one task share a WebSocket and send only what is new, falling back to HTTPS when the WebSocket path is unavailable. The WebSocket opens with the session. If it is gone, opening the task field, holding the talk key or turning on hands-free connects again without sending a request.
- `LiveTransport` is what the turn loop, previews and context rules know of a connection. `LiveSocket` implements it for OpenAI. `AntigravityLink` implements it for Gemini over one Agent Client Protocol process: each request takes a configured spare conversation in that process and carries the whole context, because Antigravity often stalls for seconds when a conversation goes on. The next spare is made while the model works. An interrupted conversation is cancelled, closed and never used again.
- `ClaudeLink` implements `LiveTransport` for Claude over the user's own Claude Code CLI in its streaming JSON mode. One process is one conversation: a task goes on in it, and whatever starts over takes a spare process that is already up. An interrupted reply ends its process, so none of it can reach a later request. The first message to a process asks for its account and models. Without a Claude plan it gets no other. The CLI reports errors as assistant text in a result marked as a success, so only streamed text is ever parsed as commands.
- `ClaudeAPI` sends Claude requests with the user's Anthropic key to the Messages API over HTTPS. It is a provider of its own, `claudeAPI`, and shares no connection or credential with `ClaudeLink`. `ClaudeConversation` implements `LiveTransport` over it: every request repeats the turns before it word for word, so the prompt cache answers for them, and only a reply that ended normally becomes one of them. Both routes take their instructions, messages and conversation length from `ClaudeCode`. The last line of a reply is handed over only after a normal stop reason, so a refused or cut-off reply cannot run half a command.
- Glance can begin checking one parsed action against the latest local ScreenCaptureKit frame while the model is still streaming the next line.
- Before clicking, Glance compares the window at the target coordinates and the pixels around the proposed click with what the model saw. If the window changed or enough pixels differ, it drops the click and the rest of that response so the next turn can re-read the screen. Glance's own windows are not in the picture, so they are left out of what the model saw; one that covers the target now still refuses the click.
- A command runs even when Accessibility cannot read its target or the focused field, and nobody is asked to approve it. The task log marks it `unreadable`. Blocked apps and shortcuts, Glance's own windows, secure input, the display, the windows, the pixels at a click, the app in front and how much of the screen changed are still checked. Whether the keyboard is still in the same field is checked only if that field could be read when the model looked or when an earlier key of the reply was sent. In an app without Accessibility a password field cannot be recognized unless secure input is on. Before typing into a field it cannot read, Glance asks the app once for its accessibility tree and waits up to 0.3 seconds for it.
- Stop, takeover, speech, new words, and the end of a session advance the ticket of `LiveGate`, which voids every older post, including late callbacks, and releases a held mouse button.

### Words and meaning

- `LocalSpeech` requires Apple Speech on-device recognition for both hold-to-talk and hands-free input. The existing transcription event stream stays in the process. Audio and recognition hints stay on the Mac. Each utterance gets the names of open and installed apps and of controls in the front window as hints. Control names are never part of a session update. `LocalSpeechEngine` selects the recognizer: `classic` (`SFSpeechRecognizer`, the default), or `dictation` and `transcriber` on macOS 26 and later. The newer ones run only if their model is already installed, and `classic` takes over otherwise. If recognition is unavailable, the user can type.
- Releasing the talk key ends a held utterance. For hands-free input, the first words start a turn. The pause detector counts consecutive quiet samples after speech, including those received before the first recognition result. It requires recognized words and 14,400 quiet samples at 24 kHz to end the audio request. New sound resets the pause. A tap, a shortcut or noise without words does not pause the task.
- `LiveBridge` advances the input gate before delivering a speech revision on the main actor. With **Act while speaking** enabled, only the restricted `VoiceNavigation` grammar can post input before the final transcript. In Live Mode, each unchanged leading clause keeps its stability time. A rewrite invalidates the changed clause and everything after it.
- Longer utterances can send up to two read-only preview updates with partial text and selected images. A preview can inform the next request but cannot enter the command parser. Glance discards stale observations. Turning **Act while speaking** off defers navigation and task requests until the final transcript.
- In **Full Desktop**, ChatGPT Live Mode can handle a standalone request to open a known app, a site or a site in a specific browser. This works after Send or the final transcript. The local shortcut requires confirmed keyboard handoff after Send. Mixed typed tasks and interrupted tasks go through the model. A dispatch receipt tells subsequent requests what already went out, even if the app is still coming forward.
- The task model decides what words mean. `cancel_current_task` ends the work, is bound to the newest words, and is ignored when anything newer has happened. Clicking a Cancel button is ordinary work.
- **Stop** ends the task and **Esc** pauses it. Holding the talk key is not a takeover. A lost transcript pauses pending work when recognized words could have changed the instruction. **Continue** and typed words supersede unfinished speech.

### Interruptions and results

- `Ledger` lists each command with its own number and whether it is queued, sent, partly sent, refused, cancelled or verified. `sent` only means that macOS took the input.
- Where a task would otherwise wait for **Continue**, `Recovery` decides whether the model gets another look first. It runs inside the open task, before its terminal event, so the run, the gate ticket and the ledger stay the same and **Esc** keeps working. `UncertainInput` holds back what may already have had its effect. `LiveBrainRun.sessionOptions` enables recovery for every Execute session, independent of capture visibility and input timing. Tests and benchmarks default to recovery off.
- A pause keeps the ledger. **Continue** makes a new request from a new picture with that list; the instruction is not submitted again and old commands are gone.
- A `done` that comes with unseen input is checked once more on a newer picture, or against the very field the text was typed into. During that check no input is sent. The check takes at most three requests, whether it looks again because the model asked to wait or inspect or because a quarter or more of the screen changed while the model answered. A `done` for which nothing was sent is also looked at again when the screen changed that much meanwhile, at most twice in a task. A stalled capture or an unclear picture ends as not verified.
- `answer` ends a task with text for the user and is not checked on another picture. It appears in a bubble next to the point the model gave, or under the capsule without one, until the user closes it, something else has to be said or the session ends. The bubble never takes the keyboard, and like every window of Glance it is in no picture.
- `note` keeps what the model has read while it scrolls or switches apps, as a request carries the current picture and at most three earlier ones. Notes live in the ledger, at most 600 characters each and 6,000 together, and every full request carries them, so they outlast the summary of a long task and a pause, and go with the task. `notes_rewrite` replaces them all with a shorter version. A note is one line and commands may follow it, but it can quote the screen: once a later line of the reply reads as prose or as a list item, nothing from there on runs. Logs hold only the length of notes and answers.
- Nothing on the screen cancels a request. Each turn takes the newest picture, asks once and runs the reply as it streams. What has changed since the picture is looked at right before each command is sent, and a refused command drops the rest of the reply. A click is checked against the window and the pixels at its point. A key is checked against the app in front, the element that has the keyboard, new windows of that app, and whether a quarter or more of the screen is different. When `open_app` brings another app to the front, the first key after it in the same reply is not compared with the screen and windows from before the app opened, only with that app being in front; later keys are compared with what that first key found. These first keys therefore go to the app without another look at the screen, even if it shows something the model did not expect on launch; password fields, secure input and blocked apps still refuse them. Any later line of that reply with a point, also an `inspect` or `answer`, ends the reply, because the point is from the picture before the app opened. An `open_app` for the app already in front excuses nothing. After three keys in a row held back because that much of the screen had changed, the task stops and says so.
- The context holds the instructions, the ledger and recent steps, the app in front and the role of the focused element, and the newest picture, plus earlier screens when it starts over. Long tasks are summarized. No Accessibility tree is sent.
- A chained request goes on from the model's last reply and uploads only its new pictures: the current screen and any `inspect` part. One context holds at most six `input_image`s; a request that would go past that starts over instead. A refused command or a wait the screen cut short keeps the chain: on the WebSocket the end of the reply is awaited for at most 150 ms, and the next request says which lines did not run. Speech, new words, a stop or a takeover leave no chain, also when the rest of the reply arrives later.
- A request that starts over, after six pictures, on a new connection, after a retry or over HTTPS, shows up to three earlier screens of the task: the last two of other apps and one other page of the app in front, oldest first, as the same JPEGs that were uploaded before. With the current screen and an `inspect` part that is at most five pictures. A screen counts as another one when at least a tenth of it differs, so quick work on one screen, such as a target grid or a game board, carries none. Screens taken while a blocked app was in front are not kept. Only the JPEG and its signature are kept, and they are dropped when the task ends or pauses and with new words.
- After switching apps, standard timing waits for 120 ms of quiet, up to 800 ms. [Live Mode](live-mode.md) can use a material change confirmed by later capture checks. A standalone wait or a check for a named control can credit time while the model was responding, provided the capture is current and follows any required input. A stopped task abandons pending screen waits.
- After four turns in a row that only switched apps, with no other input and no note, the results tell the model so, once.
- When the screen capture fails, its own thread drops the picture and closes the gate for good. The app then ends the session and Talk, and only **Start Now** begins again.
- `inspect` adds a region cut from the original capture, because the model's overview has a long edge of 1280 pixels.
- `Steering.swift` lets a newer speech revision update an in-flight read-only preview on the same screen. Preview traffic uses a separate subscription connection from executable commands.

## Package layout

| Target | Responsibility |
| --- | --- |
| `Sources/SkySteerApp` | Setup (`Connect OpenAI`), menu bar, explicit start of Execute, floating capsule, and Task History UI. |
| `Sources/LiveBrain` | OpenAI Responses requests, WebSocket and HTTPS fallback, the lasting Gemini and Claude connections, connection warm-up, action-line parser, pre-click screen/window/pixel target checks, Accessibility password-field and secure-input checks, action ledger, and input gate. |
| `Sources/Providers` | Provider configuration, model verification, warm-up throttling, local chat streaming, the Antigravity and Claude Code processes and Apple on-device speech recognition. |
| `Sources/MacDesktop` | macOS permissions, takeover monitoring through an event tap that passes every event on unchanged, and `CGEvent` mouse/keyboard synthesis. |
| `Sources/SkySteerCore` | Shared domain contracts (commands, desktop/window metadata, frames, events, rejections) and static hard-line policy lists (blocked app bundle IDs and the log out and lock screen key chords). |

Unit tests in `Tests/` mirror these five targets and run completely offline using fake screens, fake models, and fake input sinks. See [CONTRIBUTING.md](../CONTRIBUTING.md) and [AGENTS.md](../AGENTS.md) for development commands and safety red lines.
