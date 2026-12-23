# Clarity: a CSP scriptable PP filter

Clarity fixes the CSP image-quality problems that can be fixed from the Lua layer:

| CSP weakness | What Clarity does | Default |
|---|---|---|
| TAA / DLSS / FSR softness | AMD-style contrast-adaptive sharpening (no halos on flat areas) | on |
| Banding in skies, fog, night gradients (8-bit output) | Gradient debanding plus triangular dither | on |
| No contact shadows unless Extra FX is on | Half-res depth AO with a bilateral upsample. Spares lights, emissives and sky | on |
| YEBIS tonemapping clips highlights and shifts hues (orange sunsets turn yellow) | AgX tonemapping straight from the HDR buffer | **off** (replaces your YEBIS filter's look) |
| Exposure pumping on tunnel and cockpit transitions | Centre-weighted metering with separate adapt-to-bright and adapt-to-dark speeds | with HDR |
| Blocky or flickery bloom | Soft-knee prefilter, firefly suppression, mip-chain bloom | with HDR |

### What it can't fix

Some CSP weaknesses are engine-level, and no extension can fix them: CPU draw-call overhead, shadow-map resolution and cascades, physics, VR runtime issues, and stutter from shader compilation inside CSP. Clarity only works on the image after CSP has rendered it.

## Install

Run **Clarity-Setup.exe**. It finds Assetto Corsa through Steam, copies Clarity into it and switches it on. If another scriptable filter was active, such as Pure's, uninstalling Clarity switches that one back on.

To remove it, use **Settings > Apps > Clarity for Assetto Corsa** in Windows, or run `Uninstall Clarity.exe` in the filter's folder. Your Clarity settings are kept unless you tick the box to delete them.

`Clarity-Setup.exe /S` installs without windows; `/NOACTIVATE` leaves the filter slot alone. To build the installer, run `.\tools\installer\build-installer.ps1` (needs [NSIS 3](https://nsis.sourceforge.io)); it writes `dist\Clarity-Setup.exe`.

Or install by hand:

1. Copy the `clarity` folder to `assettocorsa/extension/lua/pp-filters/clarity`.
2. In Content Manager, go to Settings → Custom Shaders Patch → Graphics adjustments → **Scriptable filters**. Turn on **Active** and set the filter script to `clarity`.
3. Settings show up under the filter in Content Manager. In-game, open the **Clarity** window from the apps/settings list to tweak live.

In the Clarity window:

- **Roll back last update** is offered only while the installed files are the ones that update wrote. After you install another version by hand or with the setup, the old backup is dropped.
- **Compare** splits the screen, with the original image on the left and Clarity on the right.
- Switching an effect on or off keeps the previous look for the moment its shader compiles, instead of flashing the unprocessed image.
- **Reset to defaults** and **Use Content Manager settings** undo what you changed there.
- Changes made in this window win over Content Manager's until you edit the settings in Content Manager again; the newest edit wins.
- Hover a control for a short explanation, and Ctrl+click a slider to type a value.
- Values outside a setting's range, for example from a hand-edited file, are brought back into range.

## Using Clarity with Pure: nothing is lost

CSP runs one scriptable filter at a time, and Pure normally uses that slot for its LDR filter bridge. When Pure (or Pure LCS) is your WeatherFX, Clarity hosts that bridge itself:

- **Pure's bridge runs unmodified.** Clarity loads it from your Pure install at runtime, so every LDR effect Pure selects keeps working. That includes spice effects, the C13 / SimCoach / ExilitayRealism add-ons, calibration and curved screen. One exception: the labels and colour bars of Pure's calibration overlay are drawn straight to the screen, so Clarity's pass covers them. To use that overlay, switch the filter script back to `pure` for the moment. Nothing of Pure is copied into Clarity, and a Pure update is picked up automatically.
- **Clarity's effects go on top.** Pure's finished image is captured into a canvas, then sharpened, debanded, AO'd and dithered.
- **HDR mode turns itself off,** because Pure already does its own tonemapping and eye adaptation.
- **Pure is never lost.** If capturing Pure's image fails on some CSP build, the self-test catches it, and from then on Pure draws straight to the screen as if it had the slot itself. Clarity's effects pause, but Pure's look is untouched. The same happens if Clarity's own code can't run.
- **Unaffected:** Pure's weather, sky, clouds, lighting and apps (Pure Config, Pure Planner) are a separate WeatherFX script.

To turn the hosting off, set `CLARITY_PURE / HOST = 0`.

## When a newer or older CSP is installed

Clarity remembers which CSP build it last ran on. On the next load after an upgrade or downgrade, before your first lap:

1. **Re-adapt locally, no download needed.** It re-probes the API, reads the installed CSP's own shader templates (`extension/internal/shader-tpl`), and turns off anything that template can't support before a shader is compiled. All self-test verdicts reset, and each effect is re-tested on the new build.
2. **Fetch the matching release** (if an update URL is set). About half a second after load it asks the update server for the release built for this CSP build:
   - **Newer CSP:** installs the newest release whose CSP range covers it.
   - **Older CSP:** if the installed release doesn't cover that build, installs the newest one that does, even if that's an older Clarity version.
3. **Apply it at a safe moment.** The download is verified in the background, and the files are replaced the next time you pause, open the menu or watch a replay, never while you drive. The Clarity window also has an **Install now** button. If the new code fails to load, the files are rolled back and the previous version keeps running.

The in-game Clarity window shows what happened, for example *"CSP downgrade detected: 0.3.1 (build 3412) → 0.2.11 (build 2998). Clarity updated itself to 1.0.4 for this CSP."*

`filter.lua` and `lib/*.lua` are the loader and safety layer. If a release replaces them, the change takes effect next session, while `core/` and `shaders/` reload instantly. Keep the loader stable and put changes in `core/`.

## Compatibility with past and future CSP builds

Clarity never checks version numbers.

- **Feature detection.** At load, `lib/caps.lua` probes every API it uses. Each effect turns on only if its API exists. A CSP without some API runs fewer effects instead of crashing.
- **Self-test after every CSP update.** A shader that fails to compile kills a CSP Lua script in a way `pcall` can't catch. So `lib/guard.lua` runs each effect on probation, one at a time, the first time it meets a CSP build, and notes on disk which one is under test.
  - If the script dies during a test, the next load tests that effect once more, because quitting the game at that moment looks the same as a crash. If it dies again, only that effect is disabled, and only for that build.
  - When the CSP build changes, every verdict resets and everything is re-tested automatically.
  - On first launch, effects come online one after another over a few seconds.
- **Two draw paths.** It uses `render.fullscreenPass` with the direct pass where available, otherwise `ui.renderShader`. The final shader compiles under either template.
- **Context awareness.** AO switches off in VR, triple-screen and custom video modes, where single-camera depth reconstruction isn't valid.
- **Black-screen protection.** If `dynamic::hdr` exists but delivers an empty image for ten seconds of driving, HDR mode turns itself off. Menus, pause and replays don't count, since they can be black for good reasons.
- **Upscaling.** With DLSS or FSR the depth buffer is smaller than the screen; AO reads its real size instead of assuming the screen's.

The minimum is any CSP that supports Lua scriptable PP filters. Older builds have no Lua filter slot at all, so nothing can run there.

## Self-updating

Adapting to a new CSP build doesn't need a download: the self-test above handles it. New Clarity code, such as a release that uses an API from a newer CSP, comes from this repository:

- Installed copies read `https://raw.githubusercontent.com/Jcedwar61/clarity-csp/main/update.ini` (the default `CLARITY_UPDATES / URL`; clear it to opt out).
- Each release's files are served from its git tag (`v1.0.0`, …), so a published release never changes.
- To publish, commit your changes, then run:

  ```powershell
  .\tools\publish-release.ps1 -Version 1.0.1
  ```

  For a release aimed at older CSPs, add a range, e.g. `-MinCspBuild 2500 -MaxCspBuild 3000`. The script runs the tests, bumps the version, tags, pushes, hashes the files and updates `update.ini`. It then builds `dist\Clarity-Setup.exe` and, if the GitHub CLI is installed, attaches it to a GitHub release for the tag (`-NoInstaller` skips that, `-SkipTests` skips the tests).

Clarity then checks whenever the CSP build changes, in either direction, and every 24 h by default. It picks the newest release whose `MIN_CSP_BUILD` to `MAX_CSP_BUILD` range covers the running build. Publish one release per CSP range by passing `-MinCspBuild` / `-MaxCspBuild` to the tool. Releases accumulate in `update.ini`, so an older CSP keeps getting the version that works for it.

- **Safety checks:** HTTPS only, a SHA-256 hash for every file, and writes limited to this folder (whitelisted extensions only).
- **Install:** all files are downloaded and verified first, and only then put in place. If a file can't be written, the previous version is restored.
- **Roll back:** the files an update replaced are backed up in Clarity's state folder, and the panel's **Roll back last update** button restores them and removes any file the update added. A version you rolled back is not installed again on that CSP build unless you press **Check for updates now**; a newer release still is.
- **When it applies:** when you pause, open the menu or watch a replay, never while you drive.
- **Failed checks** (offline, server error) are retried after an hour.

The hashes come from the same server as the files. They protect against corrupted or partial downloads, not against a compromised server, so only point the URL at a host you control.

## Files

```
manifest.ini        filter metadata + [COMPAT] CSP build range of this release
settings.ini        Content Manager settings (with defaults)
filter.lua          stable loader: CSP change detection, hot reload, rollback
core/main.lua       pipeline, settings, panel contents (hot-reloadable)
lib/caps.lua        API + shader-template detection for the installed CSP
lib/guard.lua       crash guard, per-build self-test, up/downgrade detection
lib/updater.lua     fetches the release for the installed CSP (newer or older)
lib/purehost.lua    runs Pure's LDR filter bridge inside Clarity
lib/store.lua       persistent state, kept outside every folder CSP watches
```

Clarity's own state (self-test verdicts, updater bookkeeping, live panel settings, and the backups of files an update replaced) lives in `Documents/Assetto Corsa/cfg/extension/state/clarity/`.

CSP restarts a PP filter whenever any file in its folder or its settings folder changes. So Clarity never writes there, except for the single step where an update's files are put in place.

```
shaders/*.fx        ao, lum (metering), adapt, bloom, final composite
tools/make-update-manifest.ps1
tools/tests/        tests that run outside the game (not shipped to installed copies)
```

## Tests

They run without the game. `publish-release.ps1` runs the first two itself:

```powershell
pip install lupa
python tools/tests/run_tests.py       # updater, crash guard, and the whole filter frame by frame
python tools/tests/check_shaders.py   # compiles every shader variant against your CSP's templates (needs the Windows SDK's fxc)
.\tools\tests\test_installer.ps1      # installs and uninstalls a test build against a made-up game folder (needs NSIS 3)
```
