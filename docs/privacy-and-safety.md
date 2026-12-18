# Privacy, cost and safety

What Open Voice Cursor sends to your chosen model provider, what it keeps on your Mac, what you pay for, and what it will and will not do by itself. The [security policy](../SECURITY.md) has the threat model and how to report a vulnerability.

## Cost and privacy

- **Direct to your chosen provider.** Open Voice Cursor has no backend, account, or remote telemetry, and HTTP redirects are refused. With OpenAI (the default), requests go straight to `api.openai.com` under the selected billing option. With **Local model** (experimental), Open Voice Cursor sends screenshots and instructions directly to the server you chose at `http://127.0.0.1:<port>/v1/chat/completions` on this Mac, reads no OpenAI key, and opens no OpenAI connection. Because that local server is not part of Open Voice Cursor, Open Voice Cursor cannot guarantee that nothing leaves your Mac after a request reaches it.
- **Screen and text.** While a session is open, Open Voice Cursor captures your main display locally to check targets. Each planning turn sends your chosen model provider a screenshot of it, your instruction, what was done so far, recent replies, and the identifier of the app in front. With OpenAI, `store` is set to false, the model can also ask for notes, part of that screen in full resolution, and the names of running apps, and when a request has to start the context over (such as after six pictures or on a new connection) it sends up to three screenshots from earlier in the same task again unless a blocked app was in front when they were taken. With **Local model**, only the current screenshot is sent (no earlier screens or detail crops).
- **Model checks and warm-ups.** **Check Model** sends a synthetic image to your chosen provider, never your screen. With OpenAI, passing it, starting a session, opening the task field, holding the talk key, or turning on hands-free may also send a warm-up request with a synthetic image, at most once every 20 seconds per model; these can incur charges before your first task. **Local model** skips warm-up requests.
- **Service tier.** With OpenAI, model checks, warm-ups and tasks ask for `service_tier: "fast"`, which affects what you pay. There is no setting for it. If OpenAI refuses the tier for a model, Open Voice Cursor sends its requests without it. **Local model** does not send `service_tier`.
- **Audio.** The OpenAI provider uses Apple on-device recognition while the talk key is held or hands-free is on. Audio and app-name hints stay local. Commands are sent as text. The local model provider is typing only.
- **ChatGPT.** Sign-in uses OpenAI OAuth in your browser. Credentials are kept in Keychain. Sign out to remove them. Model checks, warm-ups and tasks use the allowance you authorized. Selecting API key enables separate API billing.
- **API key.** A pasted OpenAI key that passes **Check Model** is saved in your Keychain, on this Mac only, and filled in again at the next launch when OpenAI is selected. **Forget Key** removes it. It is never written anywhere else, and is never read or sent while **Local model** is selected. Changing the provider, key, model, port, coordinate space or effort ends the session. [How launch keys work](setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](setup.md#task-history-and-diagnostics) stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts, fixed reason codes and the build revision, without screenshots, audio, task text, answers or keys.
- **Recordings.** **Record Sessions for Review** in the menu bar is off until you turn it on, and then stays on, also after a restart, until you turn it off. While it is on, Open Voice Cursor saves instructions, the screenshots it sent to the model, model replies, commands, notes and answers on your Mac. Recordings are never uploaded and never contain audio or keys. [What is saved and how to delete it](setup.md#session-recordings-for-review)

## Safety and limits

Open Voice Cursor can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

It blocks recognized password fields, certain apps such as script editors and password managers, and the log out and lock screen shortcuts. It clicks and types even when it cannot read the target or tell which field has the keyboard, as in apps without Accessibility support. In those apps it cannot recognize a password field unless macOS secure input is on, and may click it or type into it. Terminals are not blocked: a command typed there runs with your account's rights. An OpenAI task has no limit on requests: it keeps sending requests until it ends or you stop it (a **Local model** task stops after 40 turns). Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](../SECURITY.md).

### Pre-click target checks

![Illustration of Open Voice Cursor dropping a click when a warning replaces Export PDF with Replace.](assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, Open Voice Cursor checks the window and nearby pixels before clicking, skips the click, and looks again.
