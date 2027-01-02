# Changelog

All notable changes to Code2Video are recorded here.
Format loosely follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.1.8 beta] — 2026-12-27

- Build 23 (version unchanged, shown as "0.1.8 (23)"): thorough
  fix for `[poll capture frame 2958/2989] unsupported type` on
  knalpot-brong — even the short poll-status eval is rejected by
  WKWebView late in a long/hot render and 3 retries were not
  enough. Capture evals (start/poll/chunk) now retry up to 10
  attempts with 0.5–5s backoff (~30s, "unsupported type" only);
  if that still fails the render webview is reloaded with the
  same bundle and the same deterministic frame recaptured (max
  2 reloads). iOS renders now checkpoint to disk in 150-frame
  MP4 segments keyed by project+config identity: a failed or
  cancelled render resumes from the last completed segment (the
  render button becomes "Lanjutkan render (frame N)"), segments
  are concatenated passthrough before the usual audio mux, and
  the checkpoint is cleared only after the joined file exists.
  Android `RenderEngine` parity for patient retry + webview
  reload. Speed: capture poll 50ms -> 10ms, dataURL chunk
  200k -> 256k chars, conversion pipeline deepened with
  backpressure (Hybrid 4 frames in flight, other modes 2;
  Android encode queue likewise) so capture overlaps
  conversion/append instead of waiting on it. JPEG quality
  unchanged (0.85).
- Build 22 (version unchanged, shown as "0.1.8 (22)"): fix
  `[poll capture frame 2484] JavaScript execution returned a
  result of an unsupported type` on knalpot-brong — build 21
  moved the heavy capture work out of the capture-start eval,
  but the poll eval still returned the whole frame dataURL
  (~350–450k chars) in one `evaluateJavaScript`, and WKWebView
  rejected it mid-render. Poll now returns only a short status
  (`WAIT:n` / `DONE:length`); the dataURL is fetched in chunks
  of at most 200k chars per eval (`poll-chunk` label), assembled
  and length-checked natively. A poll/chunk eval that still
  fails with "unsupported type" is retried up to 3 attempts
  (the captured result stays in JS, so no frame is redrawn).
  Android `RenderEngine` parity.
- Build 21 (version unchanged, shown as "0.1.8 (21)"): fix
  `[capture-start frame 2058] JavaScript execution returned a
  result of an unsupported type` on knalpot-brong — the labelled
  error proved the capture-start eval itself failed on the heavy
  scene-transition frame (t=68.6s, reflection + five characters
  return after the engine segment), even though the script
  returns the string `'WAIT'` and the same frame captures as a
  normal string dataURL in Chromium. The capture work no longer
  runs synchronously inside `evaluateJavaScript`: capture-start
  only schedules it with `setTimeout(..., 0)` and returns
  `'WAIT'` immediately, the frame is drawn in the timer task and
  the result is polled (iOS `ProjectRenderer`, Android
  `RenderEngine` parity). A capture eval that still fails with
  "unsupported type" is retried on the same deterministic frame,
  up to 3 attempts; other errors are not retried.
- Build 20 (version unchanged, shown as "0.1.8 (20)" in the UI
  header): every native JS eval carries a label
  (config/preview/capture-start/poll/waitReady/mix/code-pause) and
  any native JS error now reports `[label · 0.1.8 (20)]` plus the
  original message, so a failure on device names the exact eval
  site and proves which build is installed.
- Build 19 (version unchanged): the last two direct
  `evaluateJavaScript` calls (code-preview pause) now go through
  `c2vEvaluateJS` too — grep shows zero direct evals outside the
  wrapper — and NaN/Infinity results coerce to a clear `ERR:`.
  The build number bump makes sideload actually replace the
  previous same-version IPA.
- Fix "JavaScript execution returned a result of an unsupported
  type" (vario-cinematic): WKWebView `evaluateJavaScript` rejects
  Promise/object results. `__capture` now always returns a string
  (a clear `ERR:delayRender masih pending` while handles are
  pending; waiting moved into `__captureAsync`, which recaptures
  after `continueRender`). The Rust config/capture JS coerces any
  non-string result to a clear `ERR:`, and every native eval
  (iOS `c2vEvaluateJS`, Android `WebEngine.eval`) wraps its script
  so the completion value is forced to string/number/boolean/null.
- Fix motor-bengkel SyntaxError "Unexpected token ')'": generic
  call type arguments containing a function type
  (`useState<null | ((t: number) => void)>(null)`) are now stripped
  — balanced parens/brackets/braces and `=>` are allowed inside
  `<...>` instead of rejecting the whole generic. Also fixed:
  type annotations on second-and-later declarators
  (`const a = 1, foo: any = null`), and decorated class
  declarations now end their IIFE with `;` so a following statement
  on the same line parses. The three vendor now also bundles
  GLTFLoader and the postprocessing passes (EffectComposer,
  RenderPass, UnrealBloomPass, OutputPass, ShaderPass, MaskPass),
  which motor-bengkel imports from `three/examples/...`.
- Show the real first JS error when a bundle crashes at load
  (motor-bengkel 31 MB): the shell now installs
  `window.onerror`/`unhandledrejection` capture before assets,
  vendor, and bundle, because a syntax error in the bundle script
  cannot be caught by the try/catch in that same script — the whole
  script fails to parse and `__getConfig` is never registered, which
  used to surface as the misleading "__getConfig is not a function".
  Config/capture/preview JS and the ready check now report the
  captured first error (or a clear "bundle gagal dimuat" message).
  Importing `.glb`/`.gltf`/`.html`/`.wasm` (and similar) from
  `public/` now returns the disk asset URL instead of "module not
  found", and importing code from `public/`/`vendor/` fails at
  bundle time with a clear staticFile/move-to-src message.

- Fix black preview for iframe-player projects (puding-terakhir):
  public web assets (.html/.js/.mjs/.css/.json/.txt/.xml/.wasm)
  are no longer dropped at import; they are served from disk with
  path-preserving asset URLs so relative references inside
  player.html (vendor three, font) resolve, and the shell loads
  with the asset origin so the parent can read the iframe window.
  The JS runtime now reuses DOM elements per render path and
  honors effect dependency arrays, so an iframe is not reloaded
  every frame. JSON module `default` is non-enumerable, so
  JSON.stringify of an imported story no longer throws circular.

- Fix OOM render (iPhone 12, balap-motor): binary assets over 1 MB
  (or past an 8 MB embed budget) are no longer embedded as base64
  data URIs in `window.__assets` — the old shell duplicated each
  base64 asset under 3 keys, so a 45 MB model project produced a
  ~180 MB HTML page and the render web process was terminated.
  Large assets are written to disk at import and served to the
  WebView through a custom scheme (`c2v-asset://` via
  WKURLSchemeHandler on iOS, `https://c2v-assets.local/` intercept
  on Android) with CORS headers and Range support; `staticFile`
  returns that URL, so `fetch(staticFile(...))` works without a
  base64 copy. Small assets keep the exact old data-URI behavior.
  Per-asset cap raised 32 MB -> 96 MB, total assets 64 MB -> 256 MB
  (iOS). Mesin-format VO/font are served from disk the same way
  instead of base64 in the bundle.
- Fix: the ZIP preview WebView is released during render and
  restored afterwards (preview + render used to hold the same
  bundle/models in two web processes at once). iOS and Android.
- Fix: mesin music/SFX mix WAV is synthesized lazily when native
  asks for it and freed after fetching, instead of a base64 string
  held in every WebView. iOS code-mode preview loop now pauses
  during render (Android already did).

## [0.1.7 beta] — 2026-12-27

- Fix: ZIP projects without `src/index.ts(x)` (e.g. balap-motor.zip)
  are no longer rejected. Entry detection now also tries
  `package.json` (`remotion.entry`/`main`/`module`/`exports`),
  nested `index.ts(x)`, `src/Root.ts(x)`, and any file calling
  `registerRoot(...)`; a `Root` export without `registerRoot` is
  registered automatically. `src/index` keeps first priority, so
  existing projects bundle identically. iOS and Android.

## [0.1.6 beta] — 2026-12-27

- Fix: Code-mode stage preview no longer blurry/glitchy — canvas at
  full output resolution (max 1920 longest side), redraw only when
  the frame changes, and frame label/ruler updates throttled to
  ~10/s. iOS and Android.
- Fix (iOS): result video player no longer resets on every UI
  re-render (stable AVPlayer per result URL); preview/render web
  process termination tracked separately so one webview dying no
  longer cancels/poisons the other; Code preview reloads when
  duration/fps/resolution changes instead of looping the old
  parameters; render button no longer looks tappable while a
  project is still loading; stale audio warning/status cleared,
  partial mux file removed on audio-mux failure, empty/corrupt ZIP
  entries rejected with a clear error, and timecode no longer shows
  "00:60.0".

## [0.1.5 beta] — 2026-12-26

- Fix: render + preview now wait for `delayRender`/`continueRender`
  (native polls `__pendingDelayCount()` / awaits `__captureAsync`
  with a clear timeout) instead of capturing a blank first frame or
  accepting a Promise as a frame string. iOS and Android.
- Fix: mesin-format projects get `window.THREE` from the vendored
  three.js before `scripts/mesin.js` runs (not only in the shim
  after it), so top-level `THREE` use works without a local
  `assets/three.min.js`.
- Fix: binary assets imported from `src/` (image/font/audio/video)
  are embedded into `__assets` under their full path
  (e.g. `src/a/logo.png`), so `import logo from './a/logo.png'`
  resolves; `public/` assets keep their existing keys plus the
  full path.
- Restored the three built-in Code-mode examples
  (`rust/examples/jedag.html`, `partikel.html`, `lirikcode.html`)
  so the Rust core builds and tests from a fresh checkout.

## [0.1.4 beta] — 2026-12-26

- Settings menu (gear): language + render engine moved off the main
  screen. iOS: Metal / Standard / Hybrid (unstable). Android: GPU /
  Standard / Hybrid (unstable), with GPU family detection
  (Adreno/PowerVR/Mali/Xclipse/…). Hybrid converts frames in parallel
  (GPU + CPU lanes) with ordered append; labelled unstable.
- Fix: object-type array annotation ({...}[]) no longer breaks the
  bundle; Rust core statically linked on iOS again.

## [0.1.3 beta] — 2026-12-25

- In-app language switcher: Bahasa Indonesia (default) and English,
  ID/EN pill in the header, choice persisted. All UI strings, status
  messages, and common error messages follow the selected language.

## [0.1.2 beta] — 2026-12-25

- New "Track Code" app icon: three amber timeline bars indented like
  code lines, cut by a cream playhead.
- Preview stage fills the stage width; corner marks sit exactly on the
  preview corners.
- Scroll content is no longer covered by the bottom action bar.
- Code mode preview is no longer cropped on the right; the frame
  counter and timeline playhead follow the preview loop.

## [0.1.1 beta] — 2026-12-25

- Total UI redesign in Liquid Glass style (simulated on iOS 17):
  frosted glass panels over ambient glow, floating header and action
  bar, glass capsule mode switch, composition stats strip, preview
  stage with timeline ruler + timecode overlay, ZIP cards, editor with
  line-number gutter.

## [0.0.10 beta] — 2026-12-25

- Accessibility/UX pass: text contrast ≥ 4.5:1, Dynamic Type, ≥ 44pt
  touch targets, selected ZIP state with checkmark, "loading project"
  indicator, empty ZIP-folder state with numbered steps.

## [0.0.9 beta] — 2026-12-25

- Fixed rendered video coming out upside down (removed a wrong-way
  vertical flip when writing frames to the pixel buffer).

## [0.0.8 beta] — 2026-12-25

- Large bundler robustness audit: regex-aware scanner (a quote inside a
  regex no longer swallows following code), enum/namespace/`satisfies`/
  generics/class fields/decorators, CSS/image/font/JSON imports,
  `@/`+`~/` aliases, ZIP64 and backslash paths, wav/m4a/aac/flac/caf/
  aiff audio.
- Deferred vnode runtime: `Sequence`/`Loop`/`Freeze`/`Series` and
  context Providers now resolve correct local frames; `Img`/`staticFile`,
  `interpolate` extrapolation, `Easing` variants, `random`,
  `delayRender`.
- JavaScript errors surface clearly with a stack instead of a generic
  "A JavaScript exception occurred"; unsupported features (other npm
  packages, `React.lazy`, top-level await, encrypted ZIP) are rejected
  with messages naming the cause.

## [0.0.7 beta] — 2026-12-25

- UI revision: graphite ramp, one muted amber accent, off-white primary
  button, mono frame figures, timeline ticks. Function unchanged.

## [0.0.6 beta] — 2026-12-25

- Two-pass rendering: video first, then audio mux (compressed video
  copy, no re-encode), 10-second stall watchdog, silent fallback with a
  warning if audio fails. Fixes renders stalling mid-way.

## [0.0.5 beta] — 2026-12-25

- Fixed renders freezing at the same frame every time (AVAssetWriter
  backpressure deadlock): async waiting while pumping audio, decoding
  off the main thread, throttled progress.
- Preview scaled to fit (overlay text no longer ~3× too large), shadow
  map 2048→1024 and JPEG 0.85 for faster renders.
- Vendored three.js 0.169.0 with a minimal `@react-three/fiber` shim
  and DOM overlay compositing (landed just before 0.0.5).
