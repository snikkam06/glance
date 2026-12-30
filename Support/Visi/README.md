# Local Visi renderer

The app loads the checked-in `Support/Assets/Visi.html` into a nonpersistent WebKit view. Normal Swift builds and packaging need no Node installation. The page contains the [Visi](https://github.com/joshkim456/visi) Sprout figure in face-only framing, renderer, shaders and animation logic from the pinned `visi-react` package. It imports the same `mount` and `createVisi` functions that the React component uses. The package's internal paths may change on upgrades.

`ghost.mjs` adds a ghost that the head can turn into while **Hide from screen capture** is on: a pale draped sheet with a rippling, scalloped hem and dark eyes. The page receives a `ghost` flag and eases between the two looks; at 0 the shader draws Visi as designed. While bundling, the file edits the pinned shader and framing by exact text match, leaves `node_modules` unchanged and stops the build if an edit no longer matches. Feelings, gestures, gaze and blinks still come from Visi.

To rebuild after editing the adapter or the ghost, run these commands from this directory.

```sh
npm ci --ignore-scripts
npm run build
```

Keep the generated HTML and the Visi MIT license in Support/Assets. WebKit receives activity, expression, gesture, a normalized listening level, speaking status, whether to show the ghost, a fading mood score, a bounded gaze direction, motion preference and animation identifiers. The app converts target and cursor locations into directions before sending them. No raw coordinates, field text, microphone samples, screen images or transcript enter this page. The page cannot fetch resources and has no native message handlers. While the window is visible, the app samples two RGB colors from the rendered avatar about six times a second. The sampler only draws the local WebGL canvas into an 18 × 18 pixel buffer. It excludes transparent edges and the eyes and sends six color channels back to the native controls. The microphone, task controls and permissions stay in the app.

For a manual check, right-click the face in Settings without starting Execute. Try a feeling and a gesture, verify the return to idle, and check that Reduce Motion disables gesture previews. The menu bar uses a static monochrome template.


## Behavior

The session keeps a decaying confidence score and short-lived cues in `VisiBehavior`. Primary OpenAI task streams may start with a strictly parsed `visi FEELING [GESTURE]` line. Preview, review-only and local model requests do not ask for cues. The renderer never chooses or dispatches actions. Visi's `ballWhileWorking` option is disabled. For accents that require speaking mode, the adapter briefly uses its motion with the simulated voice level at zero, then restores the current activity.
