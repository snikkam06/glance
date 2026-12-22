# Privacy, cost and safety

What Glance sends to your chosen model provider, what it keeps on your Mac, what you pay for, and what it will and will not do by itself. The [security policy](../SECURITY.md) has the threat model and how to report a vulnerability.

## Cost and privacy

- **Direct to your chosen provider.** Glance has no backend, account, or remote telemetry, and HTTP redirects are refused. With OpenAI (the default), requests go straight to `api.openai.com` under the selected billing option. With **Local model** (experimental), Glance sends screenshots and instructions directly to the server you chose at `http://127.0.0.1:<port>/v1/chat/completions` on this Mac, reads no OpenAI key, and opens no OpenAI connection. Because that local server is not part of Glance, Glance cannot guarantee that nothing leaves your Mac after a request reaches it.
- **Screen and text.** During a session, **Full Desktop** captures the main display. [**Independent control**](setup.md#work-in-one-app) captures the chosen app’s windows on a temporary display, including its menus and dialogs. The optional app preview uses the same local images. Each planning turn sends your provider a screenshot, your instruction, progress, recent replies and the identity of the target app when known. With OpenAI, Glance sets `store` to false. The model can request notes, a high-resolution crop or a list of apps. In independent control this list contains just the selected app. When a request starts its context over, Glance can resend up to three earlier screenshots from that task, excluding images with a blocked app in front. **Local model** sends only the current screenshot.
- **Model checks and warm-ups.** **Check Model** sends a synthetic image to your chosen provider, never your screen. With OpenAI, passing it, starting a session, opening the task field, holding the talk key, or turning on hands-free may also send a warm-up request with a synthetic image, at most once every 20 seconds per model; these can incur charges before your first task. **Local model** skips warm-up requests.
- **Service tier.** With OpenAI, model checks, warm-ups and tasks ask for `service_tier: "fast"`, which affects what you pay. There is no setting for it. If OpenAI refuses the tier for a model, Glance sends its requests without it. **Local model** does not send `service_tier`.
- **Audio.** The OpenAI provider uses Apple on-device recognition while the talk key is held or hands-free is on. Audio and app-name hints stay local. Commands are sent as text. The local model provider is typing only.
- **ChatGPT.** Sign-in uses OpenAI OAuth in your browser. Credentials are kept in Keychain. Sign out to remove them. Model checks, warm-ups and tasks use the allowance you authorized. Selecting API key enables separate API billing.
- **API key.** A pasted OpenAI key that passes **Check Model** is saved in your Keychain, on this Mac only, and filled in again at the next launch when OpenAI is selected. **Forget Key** removes it. It is never written anywhere else, and is never read or sent while **Local model** is selected. Changing the provider, key, model, port, coordinate space or effort ends the session. [How launch keys work](setup.md#check-model-and-gatekeeper)
- **Diagnostics.** [Task logs](setup.md#task-history-and-diagnostics) stay in `~/Library/Logs/SkySteer/` and are never uploaded. They hold timings, action names, counts, fixed reason codes and the build revision, without screenshots, audio, task text, answers or keys.
- **Recordings.** **Record Sessions for Review** in the menu bar is off until you turn it on, and then stays on, also after a restart, until you turn it off. While it is on, Glance saves instructions, the screenshots it sent to the model, model replies, commands, notes and answers on your Mac. Recordings are never uploaded and never contain audio or keys. [What is saved and how to delete it](setup.md#session-recordings-for-review)

## Safety and limits

Glance can edit files, send messages and delete things, and does not ask first. Pausing cannot undo an action already sent to macOS. Stay nearby.

It blocks recognized password fields, certain apps such as script editors and password managers, and the log out and lock screen shortcuts. It clicks and types even when it cannot read the target or tell which field has the keyboard, as in apps without Accessibility support. In those apps it cannot recognize a password field unless macOS secure input is on, and may click it or type into it. Terminals are not blocked: a command typed there runs with your account's rights. An OpenAI task has no limit on requests: it keeps sending requests until it ends or you stop it (a **Local model** task stops after 40 turns). Misleading instructions on screen, a misheard word, or a focus change after a check can still lead to mistakes. [Read the security policy](../SECURITY.md).

### Pre-click target checks

![Illustration of Glance dropping a click when a warning replaces Export PDF with Replace.](assets/target-check.gif)

*Target check illustrated.* If a warning puts **Replace** where **Export PDF** used to be, Glance checks the window and nearby pixels before clicking, skips the click, and looks again.
