# Live Mode

In Settings, choose **ChatGPT** for billing or select [**Gemini**](setup.md#use-gemini-through-antigravity) or [**Claude**](setup.md#use-claude-through-claude-code) with its plan or [an API key](setup.md#use-claude-with-an-api-key), and leave **Live Mode** on. Start Now enables real control. To switch to standard timing, end Execute, turn Live Mode off and start a new session. **Act while speaking** is a separate switch for early navigation and read-only previews. Turn that off if you want to finish speaking before anything starts.

## What runs on your Mac

- Apple Speech transcribes the microphone on device. The hands-free pause detector counts quiet samples after speech while the recognizer prepares its first words. It still requires recognized words and a full 600 ms pause before requesting the final transcript. If on-device recognition is unavailable, use typing.
- In **Full Desktop**, Live Mode can handle a complete request like “Open Notes” or “Open Safari and visit Google” locally after Send or the final transcript. This uses the same built-in app and site list as early voice navigation. Typed launches need confirmed keyboard handoff. Longer typed tasks, typed relative commands like “go back” and corrections to work in progress still go to the model.
- With **Act while speaking** on, a stable first clause can run while the next one is still changing. In Live Mode, a following clause confirms the previous one after 42 ms of stability. The last complete clause still waits 180 ms or until the final transcript. Rewriting a clause restarts its timer and those after it. Glance adds earlier dispatches to Task History when it accepts the final transcript.
- While Execute is active, ScreenCaptureKit monitors the chosen app or main display at up to 30 frames per second. A small map of brightness changes helps select the next stable image after an action. A bounded wait lets the app continue looking even on animated screens.
- After a known navigation or focus change, the model can ask the Mac to check for a browser, a text field or a named control. A named click requires one exact Vision text match plus a matching Accessibility control in the foreground application. The app checks the target again before input. Ambiguous matches and failed checks discard dependent commands and prompt a fresh look.
- Repeated actions on matching screens and navigation cycles trigger a change of strategy. If the same attempt stalls again, Glance tries another way by itself and pauses only when that does not help. See [Going on without you](#going-on-without-you).

## Navigating menus

Glance can open a menu, right-click for a context menu or hover over a submenu row. Each menu step ends the current batch of commands. After a click, Glance can take its next look as soon as the list expands and settles. After a hover, it waits 480 ms plus a short settling period if needed. This gives a new submenu time to open after the previous one disappears, even when the app draws both menus inside one window.

With [**Independent control**](setup.md#work-in-one-app), Glance moves one app’s windows to a temporary display and includes that app alone in the capture. It converts each image point to global coordinates on that display, then stamps the directed event with the receiving window and the local point. The pointer stays with you. Keyboard events go to the selected process with their own modifiers. A task can send the app a local activation notification so controls can track the directed pointer without requesting foreground focus. Glance pairs it with a local deactivation at the end of the task unless you have brought the app forward.

If hover leaves a visible submenu arrow without children, the model can try clicking the parent once. If a popup disappears, Glance asks for a fresh decision. A lost target, changed display or mismatched capture cannot send input through the desktop. This feature uses macOS software display APIs that may be unavailable after a system update. It runs without a virtual machine.

In **Full Desktop**, **Work in → Use Mac pointer for desktop menus** is on by default. Glance moves the Mac pointer to the checked foreground target for hover, opening menus and the next menu selection. This helps apps that read the system pointer position. The pointer stays at the last target. Turning off this switch leaves keyboard focus shared. Use **Esc** to pause before taking over.

Glance asks macOS which window will receive the pointer, even when a click-through overlay covers the display. It checks that window against the foreground app and the windows visible when the model looked. For the system menu bar, Accessibility must also identify the foreground app’s menu item. A popup that opens or moves during these checks stops the action. A window that appears after the final check can still intercept input.

If a menu command is refused, Glance waits for a new instruction from the model. On an unchanged screen, a plain click at the same target still goes through the menu checks. Glance blocks attempts to substitute a hold, drag or double-click there. The model is instructed to respect input restrictions such as pointer-only navigation during recovery.

Live Mode also watches for menus after a right-click, a click on a native menu control or a move followed by a keyboard shortcut. It checks for a new pop-up window and local color changes. If the result is unclear, it can show the model the area around the target without assuming that a menu appeared.

Glance remembers a menu through a few turns of typing and inspection in the same window. With pointer alignment on, it sends a system mouse movement before clicking so custom menus can update their active row.

Glance sends individual characters and presses and releases shortcut modifiers. After typing a search or moving the selection, it takes another look before pressing Return. It checks readable field text locally. For custom fields that hide their value, the model needs a new image after typing to check the text and highlighted item. This can add one model request. A browser address can go through in one reply if Glance confirms the entire value in the field it checked. Glance discards any withheld Return. It never sends it automatically later.

Similar navigation on similar screens prompts a change of strategy. Adaptive reasoning can raise the effort for that next decision. On a matching screen in the same window, Glance withholds a third visit to the same menu target or a fourth attempt at the same navigation shortcut with the same focus. Typing into a panel and dismissing it no longer clears previous attempts. This also drops later commands in a blocked reply. If the model tries the blocked route again, that counts as an attempt and the route stays closed. Ordinary changes of menu level and different rows can still proceed.

## Going on without you

When a task runs into something, Glance no longer waits for **Continue** right away. It looks at a new picture, tells the model what went wrong and lets it try another way. The capsule shows **Re-looking** meanwhile. This works with every provider, with or without Live Mode. When a local model itself ends a task as stuck or unclear, that stands.

- It covers a model that says it is stuck or cannot confirm a result, repeated input without progress, a target that keeps moving, a Return that was withheld, a screen that does not change, replies without a command and replies that only look.
- There are three attempts in a row, and one for a result that stays unclear. Input that leads to a new screen refills them, up to ten for one instruction. Then the task pauses with the reason and **Continue**, as before.
- When a result is unclear, the clicks, text, shortcuts and Return sent before it are held back, however they are written: also a click a few pixels away or elsewhere on the same button, or a line break in text. This also applies after a planning or review step that led nowhere. They stay held until another step has run and the screen looks different, both from the unclear result and from where the input was sent. Scrolling to look for the result does not release them, and neither does a screen that changes by itself.
- The model is told to do only a separate step that is still missing. Clicking into a text field, new text and the Return for it are such steps. Where a click or shortcut could be the next step or the same one again, such as Send after a Return, it runs only if the model asks for it twice. If the model says done without new evidence, the task still ends as unclear.
- A request that fails because of the network, the server or a short rate limit is sent again with the current picture, up to five times in a row with growing waits. The model is told what the lost reply had already done, so it can go on from there. A refused sign-in, used-up quota or a longer rate limit ends the task at once.
- **Esc**, **Stop** and new words end any of these waits immediately. A question, a password field, secure input, a blocked app or shortcut, a changed display and lost input monitoring always wait for you.

A task that runs without trouble sends no additional request and waits no longer. Recovery works with **Hide from screen capture**, **Natural input timing**, or both enabled. Glance keeps the same capture settings and input timing throughout each retry.

## What leaves the Mac

Selected screenshots and text are sent to OpenAI through the signed-in ChatGPT account, to Google through the Antigravity CLI when you select Gemini, or to Anthropic when you select Claude, through Claude Code with a plan and directly with an API key. The connection carries image requests. There is no continuous video or sound upload. A task that needs [sound or video](#sound-and-video) can send one stretch of it to OpenAI. Normal action images have a 1280-pixel long edge. The model can request a native-resolution crop. After a menu step or a shortcut at the pointer, Glance can include a close-up of the changed area or nearby controls automatically. Read-only voice previews use a smaller overview when it reduces the encoded size.

Act while speaking can use up to two preview updates per utterance. With ChatGPT, an updated transcript can steer an in-flight preview while the same screen is still visible. With Gemini and Claude, it replaces the preview. The preview cannot send clicks or keys. Some navigation can already have happened locally by the time you correct a phrase. Press **Esc** to interrupt. A correction cannot undo input sent before speech was detected.

With ChatGPT, the app reuses the command WebSocket and falls back to the same account over HTTPS when needed. With Gemini, it keeps one Antigravity process and restarts it when needed. With a Claude plan, it keeps one Claude Code process per task and one in reserve. With a Claude key, each HTTPS request repeats the conversation so far. Requests and previews consume subscription usage, or are billed to the key. An optional local session recording can include task content. See [Privacy and safety](privacy-and-safety.md).

## Adaptive reasoning

With **ChatGPT** selected, end Execute and turn on **Adaptive reasoning** in Settings. It starts off and works with either screen timing mode. Your model, requested speed and base effort stay selected. For Terra, choose **None** for the fastest routine steps.

Simple actions can start on the first ordinary request at your selected effort. The model can still ask for High planning when the approach matters, and for a High review before finishing. There are no scheduled pauses to plan, raise effort or review a successful sequence.

When you explicitly ask to open an app first in a larger task, Live Mode in **Full Desktop** can use the first direct reply to open it and request planning. Glance asks the model to do this only when switching is allowed, the app is not already in front and switching preserves the context it needs. Only a single successful app launch can precede the planning request. Glance runs the usual launch checks and waits for a current picture before planning. Planning and review stay read-only.

- Planning records a short brief covering the goal, constraints, approach and observable success criteria. Continue and history compaction preserve the brief. A correction starts a fresh decision with the old brief available as background.
- The first decision after planning or a targeted fix uses at least Medium effort. Routine steps return to your base effort. A refusal can raise the next decision to Medium, and a stuck response to High.
- Once per instruction, after four successful direct action turns or two planned action turns, an optional High goal check can run alongside execution. This separate HTTPS request uses the same ChatGPT account, model and requested speed. It sends the task summary, brief and notes without an additional screenshot. It consumes subscription usage and cannot run commands. Execution never waits for it. The app drops stale replies on interruptions, corrections, phase changes and task completion.
- If the model cannot verify progress before declaring completion, the app can check a fresh screen in read-only mode. A clear missing step can lead to a separate edit under the normal input checks. The first recovery batch blocks exact repeats of the previous uncertain batch. The model can request up to two rounds of fixes. After declaring completion, final verification stays read-only.
- If the result remains unclear after Glance has looked again by itself, the capsule shows why it paused and offers **Continue**. Check what actually happened before continuing. You can also give a correction or use **Stop** to clear the task. A run that cannot make progress, encounters a safety block or loses access may still need your help.

Effort never goes below your selection or above what the model offers. Briefs and critiques travel with task requests. They stay out of diagnostic traces and can appear in opt-in session recordings. Stop discards the task context.

## Sound and video

The models that operate the Mac see still images and cannot hear. For the rare task that needs more, such as writing down what a clip says or finding when something happens in a video, the model can write `listen` with a length, `audio` or `video`, and a question. The same capture that brings the screen then brings what the Mac plays, starting with the click that began it, for up to three minutes. It ends early once the sound stops.

Glance sends that stretch once to **GPT-6.3 Astra**, the only model OpenAI lets take sound in the Responses API. For a video it adds up to 40 pictures of the screen, each only if the screen has changed. Astra answers the question in text and is not part of the task otherwise. The model you chose goes on with the answer. If nothing was playing, nothing is sent.

**On your ChatGPT plan.** Install [Codex CLI](https://developers.openai.com/codex/cli) and sign in with `codex login`. OpenAI [takes no audio](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations) with the ChatGPT sign-in of Glance itself, but does from Codex. Glance starts Codex for each question, without tools and whatever your Codex settings allow, and Codex saves nothing. It counts toward your Codex usage, also when Gemini or Claude runs the task. OpenAI does not describe this use of Codex, so it could change.

**With an OpenAI API key.** Tasks that run on your key use it for sound too. Without Codex you can add a key under **Hear this Mac** in Settings after **Check Model**, for sound alone. It costs about one cent for each minute of sound plus pictures and the answer. Glance never changes from your plan to a key during a session.

With neither, your model is not told about `listen`, and no sound is kept. Your microphone is never part of it.

- One instruction can listen at most 12 times. Something longer than three minutes has to be paused and played on.
- Pictures are samples, at most one a second, so very fast motion can be missed.
- Sound that is only shown as muted in a player cannot be heard. The volume of the Mac does not matter.

To check that it works, run the signed app with `--check-hearing`. It plays one short system sound to test the capture and sends a synthesized sentence and a generated picture to Astra twice. This uses a little of your plan, or a few cents with a key.

## Measurements

Expand **Live Performance** in Settings. **First action** measures time from Send or the final transcript until Glance dispatches the first input or launch. It includes keyboard handoff. Early voice navigation appears as time before the final transcript. A task without input shows a dash. A launch may take longer to become visible.

**First output** measures the latest model turn. **First command** adds the time until the first complete line, and **Between actions** is the median gap between the inputs of a task. The panel also shows transport, requested effort, task duration, planning and review turns, previews, local actions and blocked repeats. The avoided-turn estimate credits one turn per local navigation sequence or condition followed by an action. It cannot predict what another model run would have done.

With Gemini the panel also shows how long the Antigravity process, the protocol handshake and the first conversation took, the time to encode and send a request, reused connections, restarts and output speed. These are counters and times only.

Task History marks background goal checks separately from foreground turns. It shows the phase, requested effort and outgoing speed when available. It shows the returned speed separately. A server can return Standard even when Fast was sent. “Speed omitted” means the outgoing request lacked a tier, such as after a previous rejection. A mismatch never causes a completed action to be retried.

To compare the offline simulated workloads, run each command from the repository root. These tests use fake input and a fake model with fixed delays.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI SKYSTEER_LIVE_SMOKE
OVC_BENCH_ROUNDS=7 swift test -c release --filter LatencyBenchmarkTests
swift test --filter HarnessBenchmarkTests
OVC_BENCH_LIVE=1 swift test --filter HarnessBenchmarkTests
OVC_BENCH_LIVE=1 OVC_BENCH_ADAPTIVE=1 swift test --filter HarnessBenchmarkTests
swift test --filter AdaptiveWorkTests
swift test --filter LiveModeTests
swift test --filter "Antigravity|Claude|BenchmarkScene"
```

The latency benchmark simulates a 30 Hz screen with 0, 2, 10 or 24 loading frames. A scripted model responds after 180 ms, with another 100 ms between the first click and the named click. Compare median time to first input and completion in milliseconds, request counts, linked requests, images sent and wrong clicks. The fake server gives no speed advantage for a cache hit. This measures local scheduling and request volume. It cannot predict model accuracy or how often a real model will choose to batch.

The signed executable also offers opt-in diagnostics. `--check-local-voice` measures synthesized speech without a microphone. `--check-plan-socket`, `--check-plan-steering` and `--benchmark-plan` use the saved ChatGPT account and synthetic data. They consume plan usage. The benchmark runs standard, Live, Live and standard with the same model settings. Each trial starts a new connection, clicks two simulated buttons, and must submit the completion image to the model before reporting success. It reports first output (`first_ms`), first simulated click (`first_input_ms`), total time, requested speed and reported speeds. The benchmark never captures the desktop or posts real input. Network times vary, so compare multiple runs, successes and wrong clicks together.

### First action measurements, December 22, 2026

The main opportunities were avoiding a model round trip for a known destination, preserving stable speech across revisions and counting screen checks that already happened during inference. After a change, Live Mode gives an animation a bounded chance to settle. An early wake still discards dependent commands. The model still handles arbitrary tasks, and an unfinished command cannot become input just because the network pauses.

#### Offline comparison

The table compares seven release runs per case on the test-only baseline `f08135b` and the revised build `bd2b2ed`, using the same scripted delays. Each pair shows the baseline and new median. Times are milliseconds. The model settings were Terra, None and Fast requested. The fake server does not measure service speed.

| Workload | First dispatch | Completion | Model requests |
| --- | ---: | ---: | ---: |
| Typed app launch from Send | 225 → 43 | 229 → 50 | 1 → 0 |
| App launch from final speech, early action off | 183 → under 1 | 187 → 6 | 1 → 0 |
| Growing app and site request from first partial | 265 → 78 | 369 → 373 | 0 → 0 |
| Buttons ready at submission | 183 → 183 | 592 → 560 | 2 → 2 |
| Buttons after 2 loading frames | 403 → 368 | 828 → 756 | 3 → 3 |
| Buttons after 10 loading frames | 704 → 565 | 1122 → 959 | 4 → 3 |
| Buttons after 24 loading frames | 1134 → 1043 | 1559 → 1426 | 5 → 4 |

Every launch went to the expected destination exactly once. Both sets of 28 button trials finished with zero wrong clicks. The ready-screen first click was effectively unchanged. For the growing request the second partial arrived after 75 ms and the final about 275 ms later. The app opened earlier, but completion still waited for the final. These timings exclude microphone capture, Apple Speech and real app startup.

The hands-free sample-clock test delivers the first recognition result 250 ms into a pause. Glance then needs 350 ms of further quiet to request the final transcript. The actual recognizer can take additional time to return it.

In a separate stalled-capture test, Esc blocked new input immediately on both builds. The time for the task to close fell from 702 ms to about 5 ms when the wait began checking for Stop and takeover. A spoken correction can still arrive after an earlier action was dispatched. Glance cannot retract that input.

In a separate comparison on `bd2b2ed`, two scripts requested the same launch, planning, click and review. Putting the launch before planning moved median first dispatch from 548 to 184 ms and completion from 1231 to 1048 ms, using four requests instead of five. This measures the ordering when the model chooses it. It cannot measure how often it will do so.

#### ChatGPT plan sample

One signed `--benchmark-plan` run on `9d48122` used GPT-6.1 Terra with None effort and Standard requested. All 10 responses reported Standard. Each trial reached the verified completion screen with zero wrong clicks. Times are milliseconds.

| Trial | Live Mode | First output | First click | Completion | Requests |
| --- | --- | ---: | ---: | ---: | ---: |
| 1 | Off | 1874 | 1926 | 4976 | 3 |
| 2 | On | 1321 | 1471 | 3324 | 2 |
| 3 | On | 1379 | 1380 | 2437 | 2 |
| 4 | Off | 1450 | 1546 | 4021 | 3 |

With Live Mode on, median first click was 1425.5 ms and completion was 2880.5 ms. With it off, the medians were 1736 ms and 4498.5 ms. Most of the first-click time elapsed before the first model output. Two trials per mode on the same build cannot establish a branch speedup, real-app performance or parity with Skydive.

### Comparing system prompts

Run the signed executable with `--benchmark-prompts` to compare the original behavior instructions with version 2 in Live Mode. This uses the saved ChatGPT subscription and consumes plan usage. The four trials run in order 1, 2, 2, 1 on the same synthetic Next → Finish → Complete task. Both versions share the current command grammar, transport and local checks. Compare first input and completion times alongside turns, wrong clicks, verified frames and returned tiers. A partial run or missing tier report limits the comparison. This task does not measure speech, corrections or performance against Skydive.

`Sources/LiveBrain/LivePrompt.swift` owns the instructions. Keep dynamic task content in request inputs. Read-only previews replace execution instructions entirely. Run `swift test --filter PromptTests` offline to check the two request bodies and preview separation.

#### December 21, 2026 sample

Two runs on the signed staged build used GPT-6.2 Sol, Low effort and Standard speed. All 16 responses reported Standard. Every trial finished in two turns with the completion screen submitted and zero wrong clicks. Times below are milliseconds from task submission in trial order within each version.

| Prompt | Live instruction bytes | First simulated click | Completion | Median completion |
| --- | ---: | --- | --- | ---: |
| Original | 7,973 | 1970, 1661, 1515, 2020 | 3320, 3115, 2709, 3928 | 3217.5 |
| Version 2 | 7,391 | 1883, 1528, 1776, 1721 | 3250, 2792, 3180, 3256 | 3215 |

The small difference in median completion is within observed run-to-run variation. These measurements do not establish a speed improvement.

### Multi-step challenges

Run the signed app executable with `--benchmark-challenges` to use the saved ChatGPT subscription on simulated screens. This consumes plan usage. Each round starts with a fresh connection and a Next button. The second screen shows two blue choices. The model must receive the final Complete screen and finish without a wrong input. All input goes to an in-memory sink.

- **Correction** interrupts the second model request after 120 ms. The speech gate holds input for 350 ms, then receives a synthetic final transcript changing the requested side. This measures recovery after recognition. It excludes microphone, transcription and partial speech processing.
- **Ambiguity** asks for the blue option. Either click before asking is a failure, even a lucky guess. The harness replies immediately to one clarification question after Next. It scores the question event, not the quality of its wording.
- **Movement** swaps two numeric labels 120 ms after the second request. The larger number changes sides. A stale click reaching the sink fails the trial. The model must receive a fresh frame showing the swap.

Times start at initial submission. `recovery_ms` measures from delivery of the correction or clarification to the second click. Canceled requests can leave missing speed reports. Compare reported tiers and missing counts separately. No real desktop, audio, or Skydive session is involved.

The default challenge comparison runs v1, v2, v2, v1 across all three scenarios. Add `--against-v2` to run v2, v3, v3, v2. Version 3 adds guidance for resuming after clarification and for re-evaluating a click explicitly refused before dispatch. Neither comparison changes permission or focus checks.

#### December 21, 2026 challenge results

GPT-6.2 Sol, Low effort, Standard requested. Each table entry is the median of two trials in milliseconds. Recovery begins at the final transcript or clarification. All first-pair trials took four model requests, with no wrong inputs.

| Scenario | Prompt | First click | Completion | Recovery |
| --- | --- | ---: | ---: | ---: |
| Correction | v1 | 1946.5 | 5651.5 | 1442 |
| Correction | v2 | 1852.5 | 5289 | 1613 |
| Ambiguity | v1 | 2134 | 6915.5 | 1436.5 |
| Ambiguity | v2 | 1824.5 | 5881.5 | 1303 |
| Movement | v1 | 1650 | 5562.5 | — |
| Movement | v2 | 1567.5 | 5719.5 | — |

Second comparison, using fresh v2 trials as the control. All trials again took four requests with zero wrong inputs.

| Scenario | Prompt | First click | Completion | Recovery |
| --- | --- | ---: | ---: | ---: |
| Correction | v2 | 1468 | 4921 | 1406 |
| Correction | v3 | 1793.5 | 5633 | 1324.5 |
| Ambiguity | v2 | 1855 | 7415 | 1383 |
| Ambiguity | v3 | 1733.5 | 6161.5 | 1418.5 |
| Movement | v2 | 1380 | 4905 | — |
| Movement | v3 | 1560 | 5667.5 | — |

All 24 trials completed successfully. All 88 reported tiers matched Standard. Eight interrupted requests lacked tier reports. V2 remains the default. In the second comparison, v3 reduced the median delay from correction to click by 81.5 ms, but increased the median time across six tasks from 4960 to 6161.5 ms. The scenarios are narrow and the timing samples small. These results support keeping v3 experimental. They do not establish a reliable latency advantage or Skydive parity.

### Comparing providers

Run the signed executable with `--benchmark-provider` and one of `gemini-before`, `gemini`, `gemini-continued`, `claude`, `claude-api` or `chatgpt`, optionally followed by a number of rounds and one scene (`simple`, `sequence`, `moved`, `correction`, `recall`, `visual`, `menu`, `form`, `browser`, `cancel` or `long`). This uses the model and level chosen in Settings, unless `--model`, `--effort` or `--speed` names others for this run, and consumes the plan of that provider. Each trial line lists, for every request, when it was accepted, when thinking, output, the first command and the first input came, how many commands ran, and the input, cached, thinking and output tokens. The summary gives median, 90th and 95th percentile. `claude-api` is billed to the saved Anthropic key. `--record` and a folder keep the drawn screens and the replies to them, never anything of the desktop. `gemini-before` runs Gemini the way it worked before it had a lasting connection: a process, a buffered reply and one command for every request. `gemini-continued` keeps every request of a task in one conversation.

Each round runs one task given the moment the session starts (cold) and five given when the connection is ready (warm): two buttons in a row, four buttons in a given order, a choice whose options swap while the model thinks, a spoken correction in the middle of a task, and a code that is only on the first screen and needed on the second. The app's own loop, target checks and input gate run them on a screen drawn in memory. The report has the median and 95th percentile of first output, first command, first input, time between inputs, recovery from a correction and total time, with successes and wrong clicks. With few trials the 95th percentile is simply the slowest. `swift test --filter BenchmarkSceneTests` runs the same comparison offline with a made-up server.

#### December 26 and 27, 2026 sample

Three rounds per provider on one Mac. Gemini Helium used Low thinking. ChatGPT used GPT-6.1 Terra with None effort and Standard speed. Both Gemini columns ran at the same time on December 27. ChatGPT could not be reached in that run, so its column is from the day before and has no result for the code. Entries are median / 95th percentile in milliseconds. No task had a wrong click.

| Measure | Gemini before | Gemini now | ChatGPT |
| --- | ---: | ---: | ---: |
| First output, warm, every turn | 2506 / 3497 | 1542 / 2315 | 1643 / 2869 |
| First input, cold | 2725 / 3270 | 3084 / 4212 | 2002 / 2231 |
| First input, warm | 2599 / 3012 | 1419 / 2145 | 1757 / 3015 |
| Two buttons, total | 7685 / 8774 | 3344 / 5231 | 4125 / 4627 |
| Four buttons, total | 14892 / 15755 | 3742 / 5195 | 8460 / 10429 |
| Swapped options, total | 9855 / 11305 | 6432 / 7508 | 7853 / 9780 |
| Correction, total | 8894 / 8899 | 5207 / 5471 | 5613 / 7108 |
| Correction to corrected click | 2626 / 2764 | 1691 / 2001 | 1388 / 1592 |
| Code from the first screen | 0 of 3 finished | 4737 / 5007 | not measured |

Three trials per task are too few to rank Gemini and ChatGPT where they are close. No real desktop, microphone or app startup is involved.

#### Why Gemini starts a conversation for every request

An earlier build sent each request of a task into the same conversation, which needs less text. Some replies then took 3 to 11 seconds to begin, with no more thinking than usual. Across benchmark runs and replays, that happened in 16 of 117 requests that went on in a conversation and in none of 96 that began one. Six rounds each of `moved` and `recall` in the app's own loop agreed: the slowest reply took 8.4 seconds in continued conversations and 2.3 seconds in fresh ones, and both finished every task. The delay arises between sending the request and the first output, so its cause is outside Glance and may change. Compare `gemini` with `gemini-continued` to check again.
