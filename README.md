# YouTube-to-Gemini Helper

![Sample output](docs/sample-output.png)

> 📖 **[See this for a visually explained README](https://vascode2.github.io/YouTube-to-Gemini-Helper/docs/youtube-to-gemini-helper-explainer.html)**

**How it was built:** [docs/project-build-presentation.html](docs/project-build-presentation.html) — narrative from the Cursor chat that shaped the extension, AutoHotkey, and Gemini workflow.

**macOS?** See [Mac/README.md](Mac/README.md): **Option+A** sends to Gemini, and **Option+Z** sends to the Aside AI side panel.

**Linux?** An Ubuntu / GNOME Wayland port (`ydotool` + `wl-clipboard` + the *Activate Window By Title* GNOME extension) lives in [Linux/](Linux/) — see [Linux/README.md](Linux/README.md). Linux also uses **Alt+A**, through its separately configured GNOME custom shortcut. It raises the Brave/YouTube window before sending the trigger, so Alt+A works even when Brave isn't the focused window.

**Repo hooks:** This repo ships a `pre-commit` hook in [.githooks/pre-commit](.githooks/pre-commit) that auto-refreshes a "Recent activity" footer in `README.md`, `CLAUDE.md`, and `docs/troubleshooting.md` on every commit. After cloning, run once:
```sh
git config core.hooksPath .githooks
```

**The shared contract** (what every platform must do, and what its tests assert): see [docs/contract.md](docs/contract.md). Windows/macOS/Linux hand-roll the same flow; this is the single source of truth for that invariant.

## Workflow

1. Open YouTube in Brave, Chrome, or Aside with the extension enabled.
2. Hover the video thumbnail.
3. Press a hotkey:
   - **Alt+A** — Windows AutoHotkey copies the hovered URL, sends it with `한국어로 요약해 줘` to the Gemini desktop app, verifies that the app sent it, and restores the clipboard to the plain URL. **Gemini** replies with a summary (and you can follow up in the same chat).
   - **Alt+Z** (Aside only) — same copy, but the prompt goes to Aside's built-in AI side panel in the same window instead of Gemini.

**Implementation note:** the extension uses F24 as the internal AutoHotkey-to-browser copy signal. **Alt+A and Alt+Z are the Windows user-facing hotkeys.** The Gemini desktop handoff and the Aside panel handoff both use Windows UI Automation; neither relies on window geometry.

| Hotkey | Action |
|--------|--------|
| **Alt+A (Windows)** | Copy the hovered YouTube URL → Gemini desktop app → paste the Korean summary prompt → send |
| **Alt+Z, YouTube tab in Aside** | Copy the hovered YouTube URL (brings a background Aside YouTube window forward; prefers the one under the mouse) → Aside AI side panel (opened with Ctrl+S if closed) → Korean summary prompt → Enter. The panel's auto-attached "current page" chip is removed unless it is the same video. |
| **Alt+Z, Netflix tab in Aside** (title contains `Netflix`) | Ctrl+C copies the current subtitle sentence (via the Netflix language-learning extension) → sent with "이 문장을 한국어로 해석해줘:" to the Aside AI side panel in the same window. Focus returns to the page and your clipboard is restored. |

---

## Requirements

- Windows, AutoHotkey v2, `copy.ahk`.
- **Alt+A:** the Gemini desktop app, signed in to your Google account.
- **Alt+Z:** the Aside browser with a working AI provider (`Settings > Models`), and the extension loaded in Aside. For the Netflix mode, the Netflix subtitle extension that copies the current line on Ctrl+C.
- Reload the AHK script after changes: tray icon → **Reload Script**.

## 1. Load the YouTube extension

1. Open `brave://extensions`, `chrome://extensions`, or `aside://extensions`.
2. Enable Developer mode, select **Load unpacked**, choose this repository folder, and verify the extension is enabled.
3. Open YouTube in that browser.

## 2. Run AutoHotkey

1. Install AutoHotkey v2 and double-click this repository's `copy.ahk`.
2. Confirm the **H** tray icon appears.
3. Hover a YouTube thumbnail and press **Alt+A** (or **Alt+Z** in Aside). On a watch page no hover is needed — with nothing under the cursor the extension copies the video the page is showing.
4. For auto-start, point a Startup shortcut at `AutoHotkey64.exe "<repo path>\copy.ahk"`.

## 3. Use Gemini desktop (Alt+A)

Install and sign in to the official Gemini Windows app. Keep it running; `copy.ahk` prefers its visible **Gemini** window. If the desktop app is not running, the script falls back to a Gemini Chrome PWA.

The desktop route uses Windows UI Automation to find the **Ask Gemini** composer and **Send message** button. Like the PWA route, it replaces any text already in the composer, then sends; failures are reported in `copyurl_log.txt`. The Chrome PWA keeps the existing cursorless click-and-paste route.

## 4. Use the Aside AI panel (Alt+Z)

`scripts/send_aside_panel.ps1` finds the side panel, pastes the prompt into its composer and presses Enter (opening the panel with Ctrl+S if it is closed). The helper is bounded to 40 s; on failure `copyurl_log.txt` has an `Aside UIA helper exit=… status=…` line plus a `trace:` of the last steps. Custom model providers live in `~/.aside/u/0/models.json`; if `apiKey` names an environment variable, restart Aside after changing it. Alt+Z needs the Aside YouTube/Netflix tab to be the active tab (in split view, the focused pane).

## macOS and Linux

macOS uses **Option+A** for Gemini and **Option+Z** for Aside with [Mac/](Mac/). Linux uses a separate GNOME **Alt+A** shortcut with [Linux/](Linux/).


<!-- AUTO:RECENT-ACTIVITY:BEGIN -->
<!-- This block is regenerated by .githooks/pre-commit on every commit.
     Do not edit by hand — your changes will be overwritten. -->

**Last updated:** `2026-12-24T14:13:39Z`

**Recent commits (last 5 on HEAD):**

- `c33d19f` fix(mac): prefer a visible Gemini window _(17 minutes ago)_
- `e96cc3a` docs: add author records (why.md, log.md) _(2 weeks ago)_
- `bec88b5` feat(omp): auto-commit + push hook for meaningful, verified changes _(8 weeks ago)_
- `531330e` fix(copy): watch-page fallback in the extension + latency/failure fixes in AHK _(8 weeks ago)_
- `39e42f9` fix(linux): say "that page is not YouTube" instead of blaming the split view _(8 weeks ago)_

**Files in the pending commit:**

- `CLAUDE.md`
- `content.js`
- `docs/contract.md`
- `docs/troubleshooting.md`
- `Mac/check_live_sync.sh`
- `Mac/hammerspoon/init.lua`
- `Mac/README.md`
- `README.md`
- `tests/e2e/run_e2e.mjs`
<!-- AUTO:RECENT-ACTIVITY:END -->
