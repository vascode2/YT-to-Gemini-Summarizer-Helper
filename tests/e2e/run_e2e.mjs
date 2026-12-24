#!/usr/bin/env node
// End-to-end test for the CopyURL Linux flow using the REAL extension.
//
// Unlike scripts/run_tests.sh (which mocks chrome.* and loads gemini.js by
// hand), this harness loads the actual unpacked extension into a real Brave
// instance via puppeteer-core, opens a YouTube fixture and a Gemini fixture in
// the SAME browser profile, simulates a real hover + trigger keypress, and
// asserts the hovered video's URL flows content.js -> chrome.storage.local ->
// gemini.js -> composer -> Send click. This is the genuine cross-page handoff
// that fails in the field, which a single-page mock cannot exercise.
//
// Usage:  node tests/e2e/run_e2e.mjs            (headless)
//         HEADFUL=1 node tests/e2e/run_e2e.mjs  (watch it run)
//
// Exit 0 = pass, non-zero = failure (with a diagnostic dump).

import http from "node:http";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";
import puppeteer from "puppeteer-core";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..", "..");
const FIXTURES = path.join(__dirname, "fixtures");
// The prompt format is owned by content.js (PASTE_SUFFIX = " 한국말로 요약해줘").
// Read it from the source instead of hardcoding, so changing the wording cannot
// silently desync the test from production.
function readPasteSuffix() {
  const src = fs.readFileSync(path.join(ROOT, "content.js"), "utf8");
  const m = src.match(/const\s+PASTE_SUFFIX\s*=\s*"([^"]*)"/);
  if (!m) throw new Error("content.js: PASTE_SUFFIX not found");
  return m[1];
}

// A /watch page with NO video anchor in the player/description area, plus one
// recommendation card for a DIFFERENT video: proves the page fallback fires when
// nothing is hovered AND that a hovered card still wins over it.
const WATCH_HTML = `<!doctype html><html><head><title>Some Video - YouTube</title></head>
<body style="margin:0;font:16px sans-serif">
  <ytd-rich-item-renderer style="display:block;width:400px;height:200px">
    <a id="rec" href="/watch?v=RECCARD9999" style="display:block;width:400px;height:200px;background:#448">rec</a>
  </ytd-rich-item-renderer>
  <div id="movie_player" style="width:900px;height:400px;background:#222;color:#fff">player</div>
</body></html>`;

// ---- tiny helpers ----------------------------------------------------------
const log = (...a) => console.log("[e2e]", ...a);
const fail = (msg) => { console.error("\n  FAIL  " + msg + "\n"); process.exitCode = 1; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Chrome/Chromium build that can actually load an unpacked extension.
//
// Branded Google Chrome removed --load-extension outright (crbug 401529219):
// as of Chrome 154 it is hardcoded off and the old
// --disable-features=DisableLoadExtensionCommandLineSwitch escape hatch no
// longer exists, so the extension silently never loads. Chrome for Testing,
// Chromium and Brave still honor the flag. Prefer those, and refuse a binary
// that would silently no-op rather than reporting a confusing "toast null".
function findBrave() {
  const candidates = [
    process.env.CHROME_PATH,
    process.env.BRAVE_PATH,
    // Puppeteer's own cache (npx @puppeteer/browsers install chrome@stable).
    ...puppeteerCacheChromes(),
    "/usr/bin/brave-browser",
    "/usr/bin/brave",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/usr/bin/google-chrome",
  ].filter(Boolean);
  for (const c of candidates) {
    try {
      fs.accessSync(c, fs.constants.X_OK);
    } catch {
      continue;
    }
    if (isBrandedChrome(c)) {
      log(`skipping ${c}: branded Chrome ignores --load-extension`);
      continue;
    }
    return c;
  }
  throw new Error(
    "No browser found that supports --load-extension. Install Chromium, Brave, " +
    "or Chrome for Testing (npx @puppeteer/browsers install chrome@stable), " +
    "or point CHROME_PATH at one."
  );
}

// Branded Google Chrome's version resource is "Google Chrome"; Chrome for
// Testing reports "Chrome for Testing" and Chromium reports "Chromium".
function isBrandedChrome(bin) {
  try {
    const v = execFileSync(bin, ["--version"], {
      encoding: "utf8", timeout: 10000, stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return /^Google Chrome (?!for Testing\b)/i.test(v);
  } catch {
    return false;
  }
}

// ~/.cache/puppeteer/chrome/<version>/chrome-linux64/chrome
function puppeteerCacheChromes() {
  const root = path.join(os.homedir(), ".cache", "puppeteer", "chrome");
  if (!fs.existsSync(root)) return [];
  return fs.readdirSync(root)
    .map((v) => path.join(root, v, "chrome-linux64", "chrome"))
    .filter((p) => fs.existsSync(p));
}

// ---- 1. static fixture server ---------------------------------------------
// /youtube -> youtube.html, /gemini -> gemini.html. Served on localhost so the
// rewritten content-script match patterns (http://localhost/youtube* etc) hit.
function startServer() {
  const routes = {
    "/youtube": path.join(FIXTURES, "youtube.html"),
    "/gemini": path.join(FIXTURES, "gemini.html"),
    "/watch": WATCH_HTML,
  };
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname === "/favicon.ico") { res.writeHead(204); res.end(); return; }
    const file = routes[url.pathname];
    if (!file) { res.writeHead(404); res.end("not found"); return; }
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    res.end(file.startsWith("<!") ? file : fs.readFileSync(file));
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve({ server, port: server.address().port }));
  });
}

// ---- 2. temp extension with localhost-rewritten manifest -------------------
function buildTempExtension() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "copyurl-ext-"));
  // Copy the scripts AND the icon files — Brave refuses to load an unpacked
  // extension whose manifest references missing icons.
  for (const f of ["content.js", "gemini.js", "icon16.png", "icon48.png", "icon128.png"]) {
    const src = path.join(ROOT, f);
    if (fs.existsSync(src)) fs.copyFileSync(src, path.join(dir, f));
  }
  const manifest = JSON.parse(fs.readFileSync(path.join(ROOT, "manifest.json"), "utf8"));
  // Repoint content-script matches at the local fixture server. Match patterns
  // ignore the port, so http://localhost/youtube* matches any localhost port.
  manifest.content_scripts = [
    { matches: ["http://localhost/youtube*", "http://localhost/watch*"], js: ["content.js"], run_at: "document_idle", all_frames: false },
    { matches: ["http://localhost/gemini*"], js: ["gemini.js"], run_at: "document_idle", all_frames: false },
  ];
  fs.writeFileSync(path.join(dir, "manifest.json"), JSON.stringify(manifest, null, 2));
  return dir;
}

async function main() {
  const { server, port } = await startServer();
  const extDir = buildTempExtension();
  const headful = process.env.HEADFUL === "1";
  log(`fixture server on :${port}, extension at ${extDir}, headful=${headful}`);

  // A launch failure says nothing about the product, but it does fail the suite,
  // and it happened in ~half of recent CI runs: "Timed out after 30000 ms while
  // waiting for the WS endpoint URL to appear in stdout". Chrome for Testing on
  // a cold CI runner can take longer than the 30 s default to open its DevTools
  // socket, so allow 90 s and retry once -- a genuine launch breakage still
  // fails on the second attempt with a clear message.
  const launch = () =>
    puppeteer.launch({
      executablePath: findBrave(),
      headless: headful ? false : "new",
      timeout: 90000,
      args: [
        `--disable-extensions-except=${extDir}`,
        `--load-extension=${extDir}`,
        "--no-sandbox",
        "--disable-gpu",
        "--no-first-run",
        "--no-default-browser-check",
      ],
    });
  let browser;
  try {
    browser = await launch();
  } catch (err) {
    log(`launch failed (${err.message.split("\n")[0]}); retrying once`);
    browser = await launch();
  }

  const results = {};
  try {
    const base = `http://localhost:${port}`;
    // scenario 2 reads the clipboard back from the page.
    await browser.defaultBrowserContext().overridePermissions(base, ["clipboard-read", "clipboard-write"]);

    // Open Gemini FIRST so gemini.js is registered as a storage listener before
    // the payload is queued (mirrors "Gemini tab already open" in real use).
    const gemini = await browser.newPage();
    gemini.on("console", (m) => log("gemini.console:", m.text()));
    gemini.on("pageerror", (e) => log("gemini.pageerror:", e.message));
    await gemini.goto(`${base}/gemini`, { waitUntil: "domcontentloaded" });
    await sleep(800); // let gemini.js attach listeners

    // Open YouTube and perform a real hover + trigger.
    const yt = await browser.newPage();
    await yt.setUserAgent("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/137.0.0.0 Safari/537.36");
    yt.on("console", (m) => log("yt.console:", m.text()));
    yt.on("pageerror", (e) => log("yt.pageerror:", e.message));
    await yt.goto(`${base}/youtube`, { waitUntil: "domcontentloaded" });
    await yt.bringToFront();
    await sleep(400);

    // Hover the FIRST card, then the SECOND — the trigger must copy the SECOND
    // (live hover), guarding the stale-hover regression.
    const boxA = await yt.$eval('[data-testid="overlay-a"]', (el) => {
      const r = el.getBoundingClientRect();
      return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    });
    const boxB = await yt.$eval('[data-testid="overlay-b"]', (el) => {
      const r = el.getBoundingClientRect();
      return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    });
    await yt.mouse.move(boxA.x, boxA.y, { steps: 4 });
    await sleep(150);
    await yt.mouse.move(boxB.x, boxB.y, { steps: 4 });
    await sleep(150);

    // Fire the Linux trigger key.
    await yt.keyboard.press("BracketRight");
    await sleep(300);

    // Assert the "Copied!" toast appeared.
    const toastText = await yt.evaluate(() => {
      const t = document.getElementById("copyurl-toast");
      return t ? t.textContent : null;
    });
    results.toast = toastText;
    // content.js renders a success toast as a green "✓" span + a "Copied!"
    // label span, so textContent is "✓Copied!". Assert the label is present
    // rather than exact-matching (which broke when the checkmark was added).
    if (toastText && toastText.includes("Copied!")) log("  PASS  'Copied!' toast shown on YouTube");
    else fail(`toast not shown (got ${JSON.stringify(toastText)})`);

    // Give gemini.js time to receive the storage change, insert, and submit.
    await sleep(1500);
    const gem = await gemini.evaluate(() => window.__geminiState());
    results.gemini = gem;

    const expected = "https://www.youtube.com/watch?v=VIDEO_BBBBBBB" + readPasteSuffix();
    if (gem.editorText === expected) log("  PASS  Gemini composer got the correct (live-hover) URL");
    else fail(`Gemini editor text wrong.\n        expected: ${JSON.stringify(expected)}\n        got:      ${JSON.stringify(gem.editorText)}`);

    if (gem.sendClicked === 1) log("  PASS  Gemini Send clicked exactly once");
    else fail(`Send click count = ${gem.sendClicked} (expected 1)`);

    if (gem.sendClickedWhileDisabled === 0) log("  PASS  Send was never clicked while disabled");
    else fail(`Send clicked while disabled ${gem.sendClickedWhileDisabled}x`);

    // On macOS the hotkey's bracket event copies but must not submit in a
    // Gemini browser tab alongside Hammerspoon's desktop handoff.
    await yt.setUserAgent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/137.0.0.0 Safari/537.36");
    await yt.reload({ waitUntil: "domcontentloaded" });
    await yt.bringToFront();
    await sleep(400);
    await yt.mouse.move(boxA.x, boxA.y, { steps: 4 });
    await yt.keyboard.press("BracketRight");
    const macClipboard = await yt.evaluate(() => navigator.clipboard.readText());
    if (macClipboard === "https://www.youtube.com/watch?v=VIDEO_AAAAAAA") log("  PASS  macOS bracket copies the hovered URL");
    else fail(`macOS bracket copied ${JSON.stringify(macClipboard)}`);
    await sleep(1500);
    const macSendCount = await gemini.evaluate(() => window.__geminiState().sendClicked);
    if (macSendCount === gem.sendClicked) log("  PASS  macOS bracket does not send to a Gemini browser tab");
    else fail("macOS bracket also sent to a Gemini browser tab");

    // ---- scenario 2: watch-page fallback (v1.3.0) -------------------------
    // On a watch page the player, title and blank areas hold no
    // `a[href="/watch?v=…"]`, so before v1.3.0 a press there answered
    // "no video" even though the user meant the video being watched.
    const watch = await browser.newPage();
    watch.on("pageerror", (e) => log("watch.pageerror:", e.message));
    await watch.goto(`${base}/watch?v=FALLBACK123`, { waitUntil: "domcontentloaded" });
    await watch.bringToFront();
    await sleep(400);
    const readClipboard = () =>
      watch.evaluate(() => navigator.clipboard.readText().catch((e) => "ERR:" + e.message));
    const pressF24 = () =>
      watch.evaluate(() =>
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key: "F24", code: "F24", bubbles: true, cancelable: true })
        )
      );

    await watch.mouse.move(600, 400, { steps: 2 }); // inside #movie_player
    await sleep(150);
    await pressF24();
    await sleep(400);
    const beacon = await watch.evaluate(() => document.title);
    const clipFallback = await readClipboard();
    results.watchFallback = { beacon: /\[CU:(\w+)\]/.exec(beacon)?.[1] ?? null, clipboard: clipFallback };
    if (/\[CU:ok\]/.test(beacon)) log("  PASS  press over the player resolves to the page's video (beacon ok)");
    else fail(`watch-page press did not succeed (title ${JSON.stringify(beacon)})`);
    if (clipFallback === "https://www.youtube.com/watch?v=FALLBACK123") log("  PASS  clipboard = the page's own video URL");
    else fail(`clipboard = ${JSON.stringify(clipFallback)} (expected the page's video)`);

    // A hovered recommendation card must still win over the fallback.
    const recBox = await watch.$eval("#rec", (el) => {
      const r = el.getBoundingClientRect();
      return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    });
    await watch.mouse.move(recBox.x, recBox.y, { steps: 4 });
    await sleep(150);
    await pressF24();
    await sleep(400);
    const clipCard = await readClipboard();
    results.watchFallbackCard = clipCard;
    if (clipCard === "https://www.youtube.com/watch?v=RECCARD9999") log("  PASS  hovered recommendation card still wins over the fallback");
    else fail(`hovered card copied ${JSON.stringify(clipCard)} (expected RECCARD9999)`);
  } catch (err) {
    fail("harness error: " + err.stack);
  } finally {
    log("results:", JSON.stringify(results));
    await browser.close().catch(() => {});
    server.close();
    fs.rmSync(extDir, { recursive: true, force: true });
  }

  console.log("\n=== E2E Summary ===");
  console.log(process.exitCode ? "  FAILURES ABOVE" : "  ALL GREEN");
}

main().catch((e) => { console.error(e); process.exit(2); });
