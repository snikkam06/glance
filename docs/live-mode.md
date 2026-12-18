# Live Mode

In Settings, choose **ChatGPT** for billing and leave **Live Mode** on. Start Now enables real control. To switch to standard timing, end Execute, turn Live Mode off and start a new session. **Act while speaking** is a separate switch for early navigation and read-only previews. Turn that off if you want to finish speaking before anything starts.

## What runs on your Mac

- Apple Speech transcribes the microphone on device. If on-device recognition is unavailable, use typing. Live Mode does not add an audio upload path.
- While Execute is active, ScreenCaptureKit monitors the main display at up to 30 frames per second. A small map of brightness changes helps select the next stable image after an action. A bounded wait lets the app continue looking even on animated screens.
- After a known navigation or focus change, the model can ask the Mac to check for a browser, a text field or a named control. A named click requires one exact Vision text match plus a matching Accessibility control in the foreground application. The app checks the target again before input. Ambiguous matches and failed checks discard dependent commands and prompt a fresh look.
- Repeated actions on matching screens and navigation cycles trigger a change of strategy. If the same attempt stalls again the task pauses. Use **Continue** or give a new instruction.

## What leaves the Mac

Selected screenshots and text are sent to OpenAI through the signed-in ChatGPT account. The connection carries image requests. There is no continuous video upload. Normal action images have a 1280-pixel long edge. The model can request a native-resolution crop. Read-only voice previews use a smaller overview when it reduces the encoded size.

Act while speaking can use up to two preview updates per utterance. When the same screen is still visible an updated transcript can steer an in-flight preview. The preview cannot send clicks or keys. Some navigation can already have happened locally by the time you correct a phrase. Press **Esc** to interrupt. A correction cannot undo input sent before speech was detected.

The app reuses the command WebSocket and falls back to the same account over HTTPS when needed. Requests and previews consume subscription usage. An optional local session recording can include task content. See [Privacy and safety](privacy-and-safety.md).

## Measurements

Expand **Live Performance** in Settings to see transport, the latest turn’s first output time, task duration, model turns, previews, local actions and blocked repeats. The avoided-turn estimate credits one turn per local navigation sequence or condition followed by an action. It cannot predict what another model run would have done.

To compare the offline simulated workloads, run each command from the repository root. These tests use fake input and a fake model with fixed delays.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI
swift test --filter HarnessBenchmarkTests
OVC_BENCH_LIVE=1 swift test --filter HarnessBenchmarkTests
swift test --filter LiveModeTests
```

The signed executable also offers opt-in diagnostics. `--check-local-voice` measures synthesized speech without a microphone. `--check-plan-socket`, `--check-plan-steering` and `--benchmark-plan` use the saved ChatGPT account and synthetic data. They consume plan usage. The benchmark runs standard, Live, Live and standard with the same model settings. Each trial starts a new connection, clicks two simulated buttons, and must submit the completion image to the model before reporting success. The benchmark never captures the desktop or posts real input. Network times vary, so compare multiple runs, successes and wrong clicks together.
