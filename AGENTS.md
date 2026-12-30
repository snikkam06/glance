# Glance (Open Voice Cursor fork)

## North Star

Our ultimate goal is **1:1 parity with OpenAI Skydive’s user-facing capabilities**. Match its responsiveness, continuous screen awareness, real-time voice interaction, ability to follow corrections and retain context, autonomy, and task completion speed.

Every step toward parity must **keep voice transcription on this Mac** and **use the owner’s signed-in ChatGPT subscription** for model requests. Never require cloud transcription or a separately billed API key to achieve parity.

Prioritize gaps users can observe. Compare equivalent tasks for time to first action, completion time, accuracy and recovery from interruptions. Clearly distinguish measured results from unverified parity goals.

This Codex workspace may still be named **Freefall**. It contains [snikkam06/glance](https://github.com/snikkam06/glance). The integration branch is `main`. Version 0.1.6 at `4b6e9ba` introduced Live Mode. Internal SkySteer names remain in the Swift package.

Check `git status -sb` and the current branch before editing. Base parallel work on the fork’s integration branch unless directed otherwise. Use separate worktrees for concurrent changes, preserve other agents’ edits and coordinate installs so only one build replaces the shared app.

## Defaults to preserve

- **Keep speech on this Mac.** Both hold-to-talk and hands-free use Apple Speech in `Sources/Providers/LocalSpeech.swift`. Require on-device recognition. If unavailable, offer typing. Never upload the microphone, persist audio or silently fall back to cloud transcription.
- **Use the signed-in ChatGPT subscription.** Preserve the Keychain session and `PlanAccess.reference` path for model checks, previews, tasks and HTTPS fallback. If sign-in expires and refresh fails, ask the user to sign in again. Never silently switch to billed API access. Keep API-key mode an explicit alternative. Never print or commit credentials.
- **Preserve the user’s model and speed choices.** The latency baseline uses GPT-6.1 Terra with reasoning effort None and Fast requested. The selector supports Standard, Fast and Ultrafast. Report the service tier actually returned and flag mismatches.
- **Sign app bundles with the owner’s Developer ID Application identity.** Follow the signing checks below for every package, including builds from new checkouts.

## Features already implemented

- **Act while speaking** can start recognized navigation from stable partial phrases. Longer requests can send up to two read-only preview updates with partial text and selected screenshots. A correction can steer an in-flight preview. Preview replies cannot execute commands. Discard stale suggestions. When disabled, wait for the final transcript.
- **Task continuity** keeps the recent request, visual context and sent actions across quick corrections. A follow-up like “actually make it blue” should retain the target and supersede pending work. Stop clears the context. Already dispatched actions cannot be undone by cancellation.
- **[Live Mode](docs/live-mode.md)** defaults on for ChatGPT sessions. During Execute the Mac watches the main display at up to 30 fps and sends selected images and text to OpenAI. There is no continuous video upload. Preserve adaptive waits, compact previews, detail crops, local browser and field checks, and named clicks confirmed by both Vision and Accessibility. Failed conditions drop dependent input. A task that cannot go on tries again by itself within the budget in `Sources/LiveBrain/Recovery.swift` before it pauses. That must hold back input with an uncertain effect (`UncertainInput`) and never work around a safety refusal or slow a task that runs without trouble. Keep recovery enabled with capture hiding, natural input timing, or both. Preserve both settings during recovery.
- **Hear this Mac** (`Sources/LiveBrain/Hearing.swift`) is the one exception for audio, and never the microphone. When a task cannot be done without sound or video, the model that operates the Mac may write `listen`. Glance then sends that stretch of what the Mac plays, for a video also changed screens, to GPT-6.3 Astra, which answers in text. Keep it rare: the prompt first says when not to use it, silence sends nothing, one request has a fixed number of uses, and Astra never operates the Mac. OpenAI refuses audio with Glance's own ChatGPT sign-in (`subscription_sharing_unsupported_capability`) but takes it from Codex, so this goes through the user's Codex CLI on their ChatGPT plan (`CodexEars.swift`). API-key mode uses the task's key. Without Codex the user can add an OpenAI key for sound alone. Never fall back from Codex to a key during a session, never use a saved task key for sound on a plan, and leave `listen` out of the prompt when nothing can answer. Codex is an agent whose own configuration may allow everything: keep every restriction in `CodexEars`, and end the process on anything but text. After a Codex update, check again which tools the model is offered. Keep sound in memory only and treat the answer as untrusted.
- **Latency and diagnostics** include a warm command WebSocket, response chaining, separate preview traffic, bounded retries, HTTPS recovery and Live Performance counters. Benchmark with synthetic screens. Keep subscription diagnostics separate from offline tests because they consume plan usage.

## Packaging and installation

Use the requested checkout. Confirm it contains the menu-bar app and read `Scripts/try.sh` for compatibility checks. Build on macOS 14 or later with Swift 5.10 or newer.

The local Git setting `voicecursor.signingIdentity` pins the signing certificate. In a fresh clone, match the installed app’s Developer ID Application certificate and team `B7SSWCXP73` against `security find-identity -v -p codesigning`. Pin the matching hash with `git config --local voicecursor.signingIdentity "<hash>"`. If unavailable, report the blocker. Never substitute ad hoc signing or another team.

```sh
set -eu
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI SKYSTEER_LIVE_SMOKE CODESIGN_IDENTITY
test -n "$(git config --local --get voicecursor.signingIdentity)"
Scripts/package.sh --skip-cli --out "$PWD/dist/try"
app="$PWD/dist/try/Glance.app"
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[subject.OU] = "B7SSWCXP73" and identifier "io.github.snikkam06.openvoicecursor"' "$app"
codesign -dvv "$app" 2>&1 | grep -E '^(Authority|Identifier|TeamIdentifier)='
```

Confirm the leaf authority is Developer ID Application. Packaging replaces the staged bundle only. For an explicitly requested upgrade, compare the designated requirements of the staged and installed bundles with `codesign -dr -`. Wait for active tasks to finish, quit the app normally, keep a rollback copy during replacement, then verify the installed signature, revision and launch. Report the final path. Leave macOS permission prompts and **Start Now** to the user. The [first task](docs/setup.md#first-task) controls the Mac for real.

## When changing code

Glance keeps a single native macOS app built around `LiveBrain`, OpenAI Responses and local Chat Completions tasks, and Apple on-device speech recognition. There is no CLI or offline demo product; `Scripts/package.sh` keeps `--skip-cli` compatibility.

- `Sources/SkySteerApp` owns setup, the menu bar, the start and end of Execute, the capsule, and task history UI.
- `Sources/LiveBrain` owns OpenAI Responses requests (WebSocket with HTTPS fallback), local OpenAI-compatible Chat Completions requests and vision check, connection warm-up, action-line parser, action ledger, screen and target checks, and input gate. Inspect the assembled request and streamed output when changing model behavior.
- `Sources/Providers` handles provider configuration and coordinate conversion, local Chat Completions SSE parsing, OpenAI model verification, the limit on how often a warm-up may be sent, and on-device speech transcription.
- `Sources/MacDesktop` handles macOS permissions, monitoring of takeover and the talk key (an event tap that passes every event on unchanged, so it needs Accessibility, not Input Monitoring), and real input.
- `Sources/SkySteerCore` contains shared contracts and safety policy.
- `Tests` mirrors the packages. Use a focused test first, then run the offline gates below. Package with `--skip-cli` for an app smoke check. Packaging does not test the UI.

```sh
unset OPENAI_API_KEY SKYSTEER_LIVE_OPENAI SKYSTEER_LIVE_SMOKE
swift build
swift test
# For an app smoke check, follow the signed packaging steps above.
```

Keep unit tests offline. Use fake screens, models, and input sinks. Do not capture a real desktop, submit provider requests, or inject events as part of the build or test suite.

Preserve explicit Execute consent, blocked apps, password checks, target and focus checks, and takeover. There is no rehearsal and no approval step: a command runs even when Accessibility cannot read its target or the focused field. What is known still refuses it, such as a recognized password field, secure input or a blocked app. In an app without Accessibility a password field is therefore not recognized unless secure input is on. Before the first task, the takeover listener must observe one user mouse or keyboard event. During a task, only `Esc` pauses it (clicks, drags, scrolls, other key presses and mouse movement do not). Stop, takeover, speech, new words, and the end of a session must invalidate pending input, including late callbacks, and release a held mouse button. Before the final transcript, allow only the early navigation and read-only previews described above. Holding the talk key is not a takeover, and speech without words must not pause a task. Continue must never repeat input. The model decides what words mean, so add no stop-word, risk-word or language lists. Keep keys and audio out of every file, and keep user paths out of traces, test fixtures, and recording `meta.json`. Task content — screenshots, transcripts, replies, commands, answers, and notes — may only be written to the opt-in, off-by-default local session recording; traces and test fixtures must still never contain any of it.

Use English throughout, except test inputs that need another language. Follow [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md), and write focused Conventional Commits such as `docs(docs): explain Execute permissions` or `chore(scripts): verify the app bundle`. Keep dependencies limited to Apple frameworks and the Swift standard library. Everything in the repository is licensed under [MIT](LICENSE).
