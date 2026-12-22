# Live Mode

In Settings, choose **ChatGPT** for billing and leave **Live Mode** on. Start Now enables real control. To switch to standard timing, end Execute, turn Live Mode off and start a new session. **Act while speaking** is a separate switch for early navigation and read-only previews. Turn that off if you want to finish speaking before anything starts.

## What runs on your Mac

- Apple Speech transcribes the microphone on device. If on-device recognition is unavailable, use typing. Live Mode does not add an audio upload path.
- While Execute is active, ScreenCaptureKit monitors the chosen app or main display at up to 30 frames per second. A small map of brightness changes helps select the next stable image after an action. A bounded wait lets the app continue looking even on animated screens.
- After a known navigation or focus change, the model can ask the Mac to check for a browser, a text field or a named control. A named click requires one exact Vision text match plus a matching Accessibility control in the foreground application. The app checks the target again before input. Ambiguous matches and failed checks discard dependent commands and prompt a fresh look.
- Repeated actions on matching screens and navigation cycles trigger a change of strategy. If the same attempt stalls again the task pauses. Use **Continue** or give a new instruction.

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

Similar navigation on similar screens prompts a change of strategy. Adaptive reasoning can raise the effort for that next decision. On a matching screen in the same window, Glance withholds a third visit to the same menu target or a fourth attempt at the same navigation shortcut with the same focus. Typing into a panel and dismissing it no longer clears previous attempts. This also drops later commands in a blocked reply. If the model tries the blocked route again, the task pauses. Ordinary changes of menu level and different rows can still proceed.

## What leaves the Mac

Selected screenshots and text are sent to OpenAI through the signed-in ChatGPT account. The connection carries image requests. There is no continuous video upload. Normal action images have a 1280-pixel long edge. The model can request a native-resolution crop. After a menu step or a shortcut at the pointer, Glance can include a close-up of the changed area or nearby controls automatically. Read-only voice previews use a smaller overview when it reduces the encoded size.

Act while speaking can use up to two preview updates per utterance. When the same screen is still visible an updated transcript can steer an in-flight preview. The preview cannot send clicks or keys. Some navigation can already have happened locally by the time you correct a phrase. Press **Esc** to interrupt. A correction cannot undo input sent before speech was detected.

The app reuses the command WebSocket and falls back to the same account over HTTPS when needed. Requests and previews consume subscription usage. An optional local session recording can include task content. See [Privacy and safety](privacy-and-safety.md).

## Adaptive reasoning

With **ChatGPT** selected, end Execute and turn on **Adaptive reasoning** in Settings. It starts off and works with either screen timing mode. Your model, requested speed and base effort stay selected. For Terra, choose **None** for the fastest routine steps.

Simple actions can start on the first ordinary request at your selected effort. The model can still ask for High planning when the approach matters, and for a High review before finishing. There are no scheduled pauses to plan, raise effort or review a successful sequence.

- Planning records a short brief covering the goal, constraints, approach and observable success criteria. Continue and history compaction preserve the brief. A correction starts a fresh decision with the old brief available as background.
- The first decision after planning or a targeted fix uses at least Medium effort. Routine steps return to your base effort. A refusal can raise the next decision to Medium, and a stuck response to High.
- Once per instruction, after four successful direct action turns or two planned action turns, an optional High goal check can run alongside execution. This separate HTTPS request uses the same ChatGPT account, model and requested speed. It sends the task summary, brief and notes without an additional screenshot. It consumes subscription usage and cannot run commands. Execution never waits for it. The app drops stale replies on interruptions, corrections, phase changes and task completion.
- If the model cannot verify progress before declaring completion, the app can check a fresh screen in read-only mode. A clear missing step can lead to a separate edit under the normal input checks. The first recovery batch blocks exact repeats of the previous uncertain batch. The model can request up to two rounds of fixes. After declaring completion, final verification stays read-only.
- If the result remains unclear, the capsule shows why it paused and offers **Continue**. Check what actually happened before continuing. You can also give a correction or use **Stop** to clear the task. A run that cannot make progress, encounters a safety block or loses access may still need your help.

Effort never goes below your selection or above what the model offers. Briefs and critiques travel with task requests. They stay out of diagnostic traces and can appear in opt-in session recordings. Stop discards the task context.

## Measurements

Expand **Live Performance** in Settings to see transport, the latest turn’s requested effort and first output time, task duration, planning and review turns, previews, local actions and blocked repeats. The avoided-turn estimate credits one turn per local navigation sequence or condition followed by an action. It cannot predict what another model run would have done.

Task History marks background goal checks separately from foreground turns. It shows the phase, requested effort and outgoing speed when available. It shows the returned speed separately. A server can return Standard even when Fast was sent. “Speed omitted” means the outgoing request lacked a tier, such as after a previous rejection. A mismatch never causes a completed action to be retried.

To compare the offline simulated workloads, run each command from the repository root. These tests use fake input and a fake model with fixed delays.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI SKYSTEER_LIVE_SMOKE
OVC_BENCH_ROUNDS=5 swift test -c release --filter LatencyBenchmarkTests
swift test --filter HarnessBenchmarkTests
OVC_BENCH_LIVE=1 swift test --filter HarnessBenchmarkTests
OVC_BENCH_LIVE=1 OVC_BENCH_ADAPTIVE=1 swift test --filter HarnessBenchmarkTests
swift test --filter AdaptiveWorkTests
swift test --filter LiveModeTests
```

The latency benchmark simulates a 30 Hz screen with 0, 2, 10 or 24 loading frames. A scripted model responds after 180 ms, with another 100 ms between the first click and the named click. Compare median time to first input and completion in milliseconds, request counts, linked requests, images sent and wrong clicks. The fake server gives no speed advantage for a cache hit. This measures local scheduling and request volume. It cannot predict model accuracy or how often a real model will choose to batch.

The signed executable also offers opt-in diagnostics. `--check-local-voice` measures synthesized speech without a microphone. `--check-plan-socket`, `--check-plan-steering` and `--benchmark-plan` use the saved ChatGPT account and synthetic data. They consume plan usage. The benchmark runs standard, Live, Live and standard with the same model settings. Each trial starts a new connection, clicks two simulated buttons, and must submit the completion image to the model before reporting success. It reports first output (`first_ms`), first simulated click (`first_input_ms`), total time, requested speed and reported speeds. The benchmark never captures the desktop or posts real input. Network times vary, so compare multiple runs, successes and wrong clicks together.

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
