# Mac setup (separate from Windows AHK)

This folder is a Mac-only workflow built on **[Hammerspoon](https://www.hammerspoon.org/)**. It does not change any Windows AutoHotkey files. The shared piece is the browser extension ([../content.js](../content.js) + [../manifest.json](../manifest.json)).

## What it does

Two hotkeys, both cursorless:

- **Option+A** — hovered YouTube URL → **Gemini** app.
- **Option+Z** — hovered YouTube URL → **Aside's AI side panel** (works only while the cursor is over an Aside window; this is the macOS analog of the Windows Alt+Z).

Both flows:

1. Activate the browser window (Brave, Chrome, or Aside — the window under the cursor wins) and wait until that app is actually frontmost.
2. Focus the page's web area through the accessibility API, then post a synthetic `mouseMoved` event at the current cursor position directly to the browser process so the page re-fires `mouseover` and `content.js` refreshes its `hoveredVideoUrl`. This is the macOS analog of the Windows `PostMessage WM_MOUSEMOVE` jitter. The OS cursor does **not** move.
3. Send `]` (BracketRight) so `content.js` copies the hovered URL to the clipboard; retried up to 3× while polling the clipboard for a `youtube.com` URL and the `[CU:…]` title beacon.
4. Hand the prompt off:
   - **Gemini**: prefer a visible Gemini window over a hidden one; when both the native app and the configured Safari Web App have a visible window, use the native app. Paste and send without bringing Gemini to the front.
   - **Aside**: open the AI side panel with the toolbar's **Ask Aside** control if it is closed, drop the auto-attached page chip unless it is the same video, write the prompt into the panel composer via `AXValue`, and submit with Return.
5. Restore the clipboard to the plain URL.

## Install

1. Install **Hammerspoon**: `brew install --cask hammerspoon`, then keep `Hammerspoon.app` in `/Applications`. Do **not** launch it from `~/Downloads` — macOS sandboxes it via App Translocation and your Accessibility grant won't stick across launches.
2. Launch Hammerspoon once.
3. **Grant Accessibility permission**: System Settings → Privacy & Security → Accessibility → enable Hammerspoon. If you previously granted it on a translocated path, remove that entry first, then re-add `/Applications/Hammerspoon.app`.
4. On a fresh Hammerspoon setup, copy the config. If you already use Hammerspoon for other automations, update only the CopyURL section instead of overwriting the whole file:
   ```sh
   cp Mac/hammerspoon/init.lua ~/.hammerspoon/init.lua
   ```
5. Hammerspoon menu bar icon → **Reload Config**. You should see a `CopyURL vN …` toast.
6. Install the native **Gemini** app from <https://gemini.google/mac/> (`com.google.GeminiMacOS`). Keep it running — the flow talks to it through the accessibility API.
7. Load the unpacked extension in Brave/Chrome/Aside from this repo's root: `brave://extensions` → Developer mode → **Load unpacked**. For Option+Z, the extension must be loaded in Aside as well.

## Configuration

Variables at the top of [hammerspoon/init.lua](hammerspoon/init.lua):

| Variable | Default | Purpose |
|---|---|---|
| `hotkey` | `{"alt"}` | Modifier for both chords. |
| `geminiKey` | `"a"` | Option+`geminiKey` runs the Gemini flow. |
| `asideKey` | `"z"` | Option+`asideKey` runs the Aside side-panel flow. |
| `youtubeApps` | `{"Brave Browser", "Google Chrome", "Aside"}` | Browsers to search for a YouTube window, in priority order. |
| `geminiBundleIds` | Native Gemini, then the configured Safari Web App | Bundle IDs in order of preference among visible windows. The Safari Web App ID is specific to each installation. |
| `asideBundleId` | `"at.studio.AsideBrowser"` | Bundle ID used by the Aside panel flow. |
| `geminiTitleNeedle` | `"gemini"` | Substring matched against window titles to find Gemini when the bundle ID lookup fails. |
| `pasteSuffix` | `" 한국어로 요약해 줘"` | Text appended after the URL before Cmd+V. Set `""` to paste just the URL. |
| `CONFIG_VERSION` | `"vN …"` | Stamp logged on load and shown in the ready toast — bumped on every script change so you can confirm the live build matches the file. |

## Checking the live file for drift (do this first)

`~/.hammerspoon/init.lua` is a **real file, not a symlink** to this repo, and it
also carries unrelated automation (display layout, zoom, uBar nudges), so it
evolves independently. It has silently reverted the CopyURL section at least
twice (2026-07-26, 2026-07-27) — each time while reporting a *higher*
`CONFIG_VERSION` than the fixed one, which is why the version stamp proves
nothing.

```bash
Mac/check_live_sync.sh                 # exit 1 on drift
Mac/check_live_sync.sh --section-diff  # + unified diff of the CopyURL section
```

It compares **content**, not versions: every CopyURL symbol defined in the
tracked file must exist in the live one, plus named fix markers (one per
regression that actually happened). Anything after the `-- Ctrl + mouse wheel`
banner belongs to other automation and is not compared, so live-only additions
are not flagged. Before editing the live file:

```bash
cp ~/.hammerspoon/init.lua ~/.hammerspoon/init.lua.bak_$(date +%Y%m%d_%H%M%S)
```

## Live reload & logs

- **Auto-reload**: a `hs.pathwatcher` on `~/.hammerspoon/` reloads the config whenever `init.lua` changes (Google Drive sync edits also trigger it).
- **Log file**: `~/Library/Logs/CopyURL.log` (timestamped; every `notify(...)` and key flow step is written here). Use `tail -f ~/Library/Logs/CopyURL.log` while testing.

## URL handlers (for automated testing & scripting)

These can be triggered from any terminal without focusing Hammerspoon:

| URL | Effect |
|---|---|
| `open hammerspoon://copyurl-test` | Runs the full Option+A (Gemini) flow programmatically. |
| `open hammerspoon://copyurl-test-paste` | Skips the YouTube hover/copy phase; puts a fake `TESTID_<HHMMSS>` URL on the clipboard and exercises only the Gemini focus+paste. Useful when you can't easily hover a thumbnail. |
| `open hammerspoon://copyurl-test-aside` | Runs the full Option+Z (Aside side panel) flow programmatically. |
| `open hammerspoon://copyurl-test-aside-paste` | Aside panel handoff only, with a fixed test URL — exercises panel open, chip removal, paste and Send without needing a hovered thumbnail. |
| `open hammerspoon://copyurl-reload` | Reloads the config. |

`hs.allowAppleScript(true)` is also enabled, so you can drive arbitrary Lua via `osascript -e 'tell application "Hammerspoon" to execute lua code "..."'`.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Option+Z does nothing, no toast on reload | Hammerspoon not running, or running from `~/Downloads` (App Translocation) | `pkill -f Hammerspoon`, move `Hammerspoon.app` to `/Applications`, re-grant Accessibility. |
| "URL copy failed" when the browser was not focused | `content.js` had stale `hoveredVideoUrl` because the page never saw a mousemove after coming to the front | v8+ posts a `mouseMoved` jitter to the browser process before sending Option+X. If it still misses, confirm the cursor is over a thumbnail (DevTools console: `window.__copyurlLog`). |
| `runFlow ERROR: ... nil value (method 'postToPid')` | Old Hammerspoon API | Update to v8+ which uses `event:post(app)`. |
| Paste lands nowhere on a fresh Gemini chat | The composer may not be ready | Open the Gemini chat, then try Option+A again. |
| Gemini doesn't receive the prompt | Hammerspoon couldn't find or use the selected window's composer | Ensure Hammerspoon has **Accessibility** permission and keep a Gemini chat open. |
| The YouTube toast appears but Gemini seems empty | The prompt may have gone to the other Gemini app | Check the app named in the send confirmation. Hide native Gemini if you want to use the Safari Web App instead. |

For extension-side diagnostics see [../docs/troubleshooting.md](../docs/troubleshooting.md). The Windows section's content-script notes also apply to Mac because the extension is shared.

## Differences from Windows

| Aspect | Windows ([../copy.ahk](../copy.ahk)) | Mac ([hammerspoon/init.lua](hammerspoon/init.lua)) |
|---|---|---|
| Hotkey | **Alt+A** (Gemini), **Alt+Z** (Aside panel) | **Option+A** (Gemini), **Option+Z** (Aside panel) |
| Internal extension trigger | **F24** (avoids Alt+X collision with CopyAnkitoChatGPT) | **`]`** (BracketRight; synthetic Option+X/F19 never reached the page on macOS) |
| Cursorless send to Gemini | Windows UI Automation for the desktop app; posted click for the PWA | Accessibility API in the selected native or Safari Web App window |
| Hover refresh | `PostMessage WM_MOUSEMOVE` jitter | `hs.eventtap.event.newMouseEvent(mouseMoved):post(app)` |
| Verbose logging | `kVerboseLog := true` in `copy.ahk` | always on; written to `~/Library/Logs/CopyURL.log` |
