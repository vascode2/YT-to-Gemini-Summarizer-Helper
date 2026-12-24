-- CopyURL Mac workflow (Hammerspoon)
-- Hotkeys:
--   Option+A — hovered YouTube URL -> Gemini app
--   Option+Z — hovered YouTube URL -> Aside's AI side panel (only while the
--              cursor is over an Aside window)
-- Flow (both keys):
-- 1) Activate the browser window (Brave, Chrome, or Aside)
-- 2) Send "]" so content.js copies the hovered URL
-- 3) Paste the URL + Korean prompt and submit
-- 4) Restore clipboard to plain URL

local CONFIG_VERSION = "v76 2026-12-24 CopyURL: sync Option+A for Gemini and Option+Z for Aside"

local hotkey = {"alt"}
-- Option+A keeps the original Gemini flow; Option+Z is the Aside side panel.
local geminiKey = "a"
local asideKey = "z"

local youtubeApps = { "Brave Browser", "Google Chrome", "Aside" }
local geminiTitleNeedle = "gemini"
-- Native Gemini wins when both apps have visible windows. The Safari Web App
-- bundle ID is specific to its installation.
local geminiBundleIds = {
  "com.google.GeminiMacOS",
  "com.apple.Safari.WebApp.0D968D29-0354-49AB-9CD2-1B1FA685FFBB",
}

local pasteSuffix = " 한국어로 요약해 줘"

-- Seconds to keep the YouTube window frontmost after a successful copy, before
-- switching to Gemini, so the content.js "Copied!" bubble is actually visible.
-- macOS analog of kToastDwellMs in copy.ahk. Set to 0 to skip the dwell.
local toastDwell = 0.8

local logPath = os.getenv("HOME") .. "/Library/Logs/CopyURL.log"

local function logLine(text)
  local f = io.open(logPath, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S") .. " " .. text .. "\n")
    f:close()
  end
  print("[CopyURL] " .. text)
end

local function notify(text)
  hs.alert.show(text, 2)
  logLine("notify: " .. text)
end

local function lower(s)
  if not s then return "" end
  return string.lower(s)
end

local function findWindowByTitleNeedle(needle)
  local needleLower = lower(needle)
  for _, win in ipairs(hs.window.orderedWindows()) do
    local title = lower(win:title())
    if string.find(title, needleLower, 1, true) then
      return win
    end
  end
  return nil
end

local function findGeminiWindow()
  local background
  for _, bundleId in ipairs(geminiBundleIds) do
    for _, app in ipairs(hs.application.applicationsForBundleID(bundleId)) do
      local win = app:mainWindow() or app:focusedWindow()
      if win and win:isStandard() and win:isVisible() then return win end
      background = background or win
      for _, candidate in ipairs(app:allWindows()) do
        if candidate:isStandard() and candidate:isVisible() then return candidate end
        background = background or candidate
      end
    end
  end
  if background then return background end
  -- Fallback: title-substring scan, but skip any window owned by the browsers
  -- (a YouTube video whose title contains "Gemini" would otherwise match).
  local needleLower = lower(geminiTitleNeedle)
  for _, win in ipairs(hs.window.orderedWindows()) do
    local app = win:application()
    local appName = app and app:name() or ""
    local isBrowser = false
    for _, b in ipairs(youtubeApps) do
      if appName == b then isBrowser = true; break end
    end
    if not isBrowser then
      local title = lower(win:title())
      if string.find(title, needleLower, 1, true) then
        return win
      end
    end
  end
  return nil
end

local function findYoutubeWindow()
  -- Prefer the YouTube-browser window currently under the cursor. When the user
  -- hovers a thumbnail in one browser and presses Option+A/Option+Z, that's the window
  -- they mean — even if other YouTube tabs are open in other browsers. Without
  -- this, the first app in youtubeApps (Brave) would always win, so a press while
  -- hovering in Aside/Chrome would yank Brave to the front instead.
  local function containsPoint(win, p)
    local f = win:frame()
    return p.x >= f.x and p.x < (f.x + f.w) and p.y >= f.y and p.y < (f.y + f.h)
  end
  local mousePos = hs.mouse.absolutePosition()
  local cursorHits = {}
  for _, appName in ipairs(youtubeApps) do
    local app = hs.appfinder.appFromName(appName)
    if app then
      for _, win in ipairs(app:allWindows()) do
        if win:isStandard() and win:isVisible() and containsPoint(win, mousePos) then
          table.insert(cursorHits, win)
        end
      end
    end
  end
  if #cursorHits > 0 then
    -- Multiple stacked windows can contain the point; take the frontmost.
    local ordered = hs.window.orderedWindows()
    local zIndex = {}
    for i, w in ipairs(ordered) do zIndex[w:id()] = i end
    table.sort(cursorHits, function(a, b)
      return (zIndex[a:id()] or 999999) < (zIndex[b:id()] or 999999)
    end)
    return cursorHits[1]
  end

  -- Fallback: cursor isn't over any browser window. Use the first window whose
  -- title looks like YouTube, else the frontmost window of any youtube app.
  for _, appName in ipairs(youtubeApps) do
    local app = hs.appfinder.appFromName(appName)
    if app then
      local wins = app:allWindows()
      for _, win in ipairs(wins) do
        local title = lower(win:title())
        if string.find(title, "youtube", 1, true) then
          return win
        end
      end
      local front = app:mainWindow() or app:focusedWindow()
      if front then
        return front
      end
    end
  end
  return nil
end

local function sleep(seconds)
  hs.timer.usleep(math.floor(seconds * 1000000))
end

-- ── Gemini accessibility lookups ──────────────────────────────────────────────
-- Every element the flow needs (prompt composer, send button, "stop generating"
-- button) is collected by a SINGLE traversal, and the result is cached across
-- runs.
--
-- Why: each of these used to be its own full walk of Gemini's accessibility
-- tree, and one Option+A performed eight of them. A real chat window is ~1160 AX
-- nodes and every node costs two synchronous round-trips (AXRole + AXChildren),
-- so a walk measures ~850 ms — i.e. ~6.5 s of the old ~8 s end-to-end latency
-- was spent re-deriving the same three elements over and over.
--
-- Cached elements are revalidated with one cheap attribute read before use, and
-- any miss falls back to a fresh scan, so a rebuilt window, a navigation or a
-- relaunched app can never leave us holding a dead element.
local geminiAx = {}

local function axAlive(el, wantRole)
  if not el then return false end
  local ok, role = pcall(function() return el:attributeValue("AXRole") end)
  return ok and role == wantRole
end

local function axStr(el, attr)
  local ok, v = pcall(function() return el:attributeValue(attr) end)
  if not ok then return "" end
  return tostring(v or "")
end

-- Matches the native Gemini.app (AXIdentifier="send_button" /
-- AXDescription="Submit", confirmed via live AX-tree dump) as well as the old
-- Safari Web App's "Send message", so either target works.
local function looksLikeSendButton(el)
  local id = axStr(el, "AXIdentifier")
  local desc = axStr(el, "AXDescription")
  local title = axStr(el, "AXTitle")
  return id == "send_button" or desc == "Submit" or title == "Submit"
    or desc == "Send message" or title == "Send message"
    or desc:lower():find("send message") ~= nil
    or title:lower():find("send message") ~= nil
end

-- Native app exposes this as id="stop_button" / desc="Stop response"; the PWA
-- used "stop generating" wording.
local function looksLikeStopButton(el)
  local id = axStr(el, "AXIdentifier")
  local lower = (axStr(el, "AXDescription") .. " " .. axStr(el, "AXTitle")):lower()
  return id == "stop_button" or lower:find("stop generating") ~= nil
    or lower:find("stop response") ~= nil
    or (lower:find("stop") ~= nil and lower:find("generat") ~= nil)
end

-- One traversal, all three elements. Composer preference matches the old
-- behaviour: an AXTextArea whose description mentions "prompt"/"gemini" wins,
-- otherwise the first AXTextArea seen.
local function scanGeminiUi(win)
  local found = { windowId = win:id() }
  local ok, axwin = pcall(hs.axuielement.windowElement, win)
  if not ok or not axwin then return found end

  local composerExact = nil
  local seen = 0
  local function walk(el, depth)
    if not el or depth > 40 or seen > 8000 then return end
    seen = seen + 1
    local role = el:attributeValue("AXRole")
    if role == "AXTextArea" then
      if not composerExact then
        local desc = axStr(el, "AXDescription"):lower()
        if desc:find("prompt") or desc:find("gemini") then composerExact = el end
      end
      if not found.composer then found.composer = el end
    elseif role == "AXButton" then
      if not found.sendBtn and looksLikeSendButton(el) then found.sendBtn = el end
      if not found.stopBtn and looksLikeStopButton(el) then found.stopBtn = el end
    end
    local kids = el:attributeValue("AXChildren")
    if kids then for _, k in ipairs(kids) do walk(k, depth + 1) end end
  end
  walk(axwin, 0)
  if composerExact then found.composer = composerExact end
  found.nodes = seen
  return found
end

-- Search a small neighbourhood around a known element instead of the whole app.
-- Climbs up to `levels` ancestors and does a bounded search of each ancestor's
-- subtree, returning the first match. Used to locate the send button, which sits
-- a few levels away from the composer, without crawling the chat transcript.
local function findNearComposer(composer, pred, levels)
  if not composer then return nil end
  levels = levels or 6
  local node = composer
  for _ = 1, levels do
    local ok, parent = pcall(function() return node:attributeValue("AXParent") end)
    if not ok or not parent then break end
    node = parent
    local hit, seen = nil, 0
    local function walk(el, depth)
      if hit or not el or depth > 12 or seen > 400 then return end
      seen = seen + 1
      local role = el:attributeValue("AXRole")
      if role == "AXButton" and pred(el) then hit = el; return end
      local kids = el:attributeValue("AXChildren")
      if kids then for _, k in ipairs(kids) do walk(k, depth + 1) end end
    end
    walk(node, 0)
    if hit then return hit end
  end
  return nil
end

-- Return the cached UI elements, rescanning only when necessary.
-- `need` is the field the caller is about to use ("composer"/"sendBtn"/"stopBtn").
--
-- Absence is treated differently per element, which matters for correctness:
--   * sendBtn — appears as soon as the composer has content, so a cached
--     "absent" right after a paste would be WRONG and must trigger a rescan.
--   * stopBtn — a response can start after a cached idle reading; check near
--     the composer without walking the conversation on every poll.
local function geminiUi(win, need)
  local c = geminiAx
  local usable = c.windowId == win:id() and axAlive(c.composer, "AXTextArea")
  if usable and need == "sendBtn" and not axAlive(c.sendBtn, "AXButton") then
    -- The send button only materialises once the composer has text, so a cached
    -- "absent" is genuinely stale here. Look for it near the composer first: it
    -- is a sibling/cousin a few levels up, whereas a full scan also crawls the
    -- entire chat transcript (the bulk of the ~1300 nodes).
    c.sendBtn = findNearComposer(c.composer, looksLikeSendButton)
    if c.sendBtn then
      logLine("gemini AX: send button found near composer (no full scan)")
    else
      usable = false
    end
  end
  if usable and need == "stopBtn" and not axAlive(c.stopBtn, "AXButton") then
    c.stopBtn = findNearComposer(c.composer, looksLikeStopButton)
  end
  if not usable then
    geminiAx = scanGeminiUi(win)
    if geminiAx.nodes then
      logLine("gemini AX scan: nodes=" .. geminiAx.nodes
        .. " composer=" .. tostring(geminiAx.composer ~= nil)
        .. " send=" .. tostring(geminiAx.sendBtn ~= nil)
        .. " stop=" .. tostring(geminiAx.stopBtn ~= nil))
    end
  end
  return geminiAx
end

local function findGeminiComposer(win)
  return geminiUi(win, "composer").composer
end

-- Focus Gemini's composer via the accessibility API. This is far more reliable
-- than a coordinate-based click (no cursor movement, independent of window
-- size/position). Neither the old PWA nor the native app reliably auto-focus
-- the composer on activation, so without this the paste has nowhere to land.
-- Returns true plus the composer element, so callers can reuse it instead of
-- paying for another lookup.
local function focusGeminiComposer(win)
  local composer = findGeminiComposer(win)
  if not composer then
    logLine("composer: not found via AX")
    return false, nil
  end
  local ok = pcall(function() composer:setAttributeValue("AXFocused", true) end)
  logLine("composer: AX-focus requested ok=" .. tostring(ok))
  return true, composer
end

-- Submit the composed prompt by pressing Gemini's send button via the
-- accessibility API. This is dramatically more reliable than a synthetic
-- Return: Gemini's Safari WebApp (PWA) frequently ignored a global Return
-- keystroke (observed 2026-07-17: send-key return ok=true but the composer
-- kept its text and the message was never sent), whereas AXPress on the send
-- button submits every time.
local function pressGeminiSendButton(win)
  local btn = geminiUi(win, "sendBtn").sendBtn
  if not btn or btn:attributeValue("AXEnabled") == false then
    logLine("send-button: not found via AX")
    return false
  end
  local pressed = pcall(function() btn:performAction("AXPress") end)
  logLine("send-button: AXPress ok=" .. tostring(pressed))
  return pressed
end

-- Return whether Gemini's send button currently exists and is enabled. This
-- helps detect "chip-only" pastes where AXValue remains near-empty (e.g. just
-- "\n") but the UI has accepted a payload and enabled send.
local function isGeminiSendEnabled(win)
  local btn = geminiUi(win, "sendBtn").sendBtn
  if not btn then return nil end
  return btn:attributeValue("AXEnabled") ~= false
end

-- Detect whether Gemini is still generating a response (its "stop" button is
-- present).
local function isGeminiGenerating(win)
  local stop = geminiUi(win, "stopBtn").stopBtn
  if not stop then return false end
  return axAlive(stop, "AXButton")
end

-- Retained one-shot timer.
--
-- hs.timer.doAfter returns a timer object, and a timer that is not referenced
-- anywhere can be collected before it fires — in which case the callback is
-- simply never invoked. The flow chains several doAfter steps, and the run was
-- observed to stall silently between "composer: AX-focus requested" and
-- "frontmost before paste" (the very next statement, inside a doAfter body) with
-- the Hammerspoon runloop still perfectly responsive: the timer had vanished.
-- Holding a strong reference until the callback has run removes that failure
-- mode entirely.
local pendingTimers = {}
local function after(sec, fn)
  local key = {}
  pendingTimers[key] = hs.timer.doAfter(sec, function()
    pendingTimers[key] = nil
    fn()
  end)
  return pendingTimers[key]
end

local function isWindowFocused(win)
  local focused = hs.window.focusedWindow()
  return focused and focused:id() == win:id()
end

local function sendKey(mods, key, label)
  -- Global keystroke (no app arg). We only call this once Gemini is confirmed
  -- frontmost AND its composer is AX-focused, so the event lands in the prompt.
  -- Testing showed app-targeted keyStroke reports ok but does not reach the
  -- Gemini app's embedded web content, whereas a global keyStroke does.
  local ok, err = pcall(function()
    hs.eventtap.keyStroke(mods, key, 0)
  end)
  logLine(string.format("send-key %s ok=%s err=%s", label, tostring(ok), tostring(err)))
  return ok
end

-- Verify and submit the prompt in the selected Gemini window. The AX path
-- works without activating the app; keyboard fallbacks require window focus.
--
-- expectedUrl is the STABLE copied video URL passed straight from runFlowInner
-- (NOT re-read from the clipboard). Earlier this compared the composer against a
-- fresh hs.pasteboard.getContents() snapshot, but that snapshot could disagree
-- with what actually got pasted when runs overlapped: a prior run's async
-- "restore clipboard to URL-only" (see runFlowInner) or a rapid second press
-- can mutate the clipboard between the snapshot and Cmd+V, so the exact-substring
-- check spuriously returned false and the Return was skipped even though the
-- paste was correct (observed 2026-07-17: composerLen=71 but landed=false).
local function pasteAndSubmitToGemini(geminiWin, expectedUrl)
  -- We deliberately do NOT require Gemini to be frontmost here. The paste is
  -- done via the accessibility API (composer AXValue set), which works on a
  -- background app, so the user is free to click away after the copy finishes
  -- (~0.3s after Option+A) and the URL still lands in Gemini. The frontmost state
  -- is only consulted by the Cmd+V / Return keystroke FALLBACKS below, so a
  -- synthetic keystroke can never leak into whatever app the user clicked to.
  local frontNow = hs.application.frontmostApplication()
  logLine("frontmost before paste: " .. (frontNow and frontNow:name() or "?"))

  -- Select any existing composer text first so the paste REPLACES it (prevents
  -- accumulation if a previous run's text was never submitted).
  local waitedForIdle = 0
  for _ = 1, 20 do
    if isGeminiGenerating(geminiWin) then
      sleep(0.25)
      waitedForIdle = waitedForIdle + 250
    else
      break
    end
  end
  if waitedForIdle > 0 then
    logLine("paste preflight: waited for Gemini idle ms=" .. waitedForIdle)
  end

  local usedAxSet = false
  -- Reuses the cached element; only rescans if it has died since focus.
  local composerForSet = findGeminiComposer(geminiWin)
  if composerForSet and expectedUrl and expectedUrl ~= "" then
    local payload = expectedUrl .. pasteSuffix
    local okSet, changed = pcall(function() return composerForSet:setAttributeValue("AXValue", payload) end)
    if okSet and changed then
      usedAxSet = true
      logLine("paste: AXValue set ok len=" .. #payload)
    else
      logLine("paste: AXValue set failed; falling back to Cmd+V")
    end
  end
  if not usedAxSet then
    -- Cmd+V fallback: only safe when Gemini is frontmost, otherwise these
    -- global keystrokes would land in whatever app the user clicked to.
    if not composerForSet or not isWindowFocused(geminiWin) then
      logLine("paste: Gemini composer unavailable or its window not focused; not sending Cmd+V")
      return false
    end
    sendKey({ "cmd" }, "a", "cmd+a")
    sleep(0.05)
    if not isWindowFocused(geminiWin) then return false end
    sendKey({ "cmd" }, "v", "cmd+v")
  end

  -- Verify the paste landed before submitting. Poll for up to ~1.6s: Gemini's
  -- composer can be momentarily unavailable/empty right after Cmd+V (especially
  -- while a previous response is still generating), reflecting the pasted text
  -- only a beat later. A single 0.25s read would spuriously see an empty
  -- composer and skip the submit, leaving the prompt sitting un-sent.
  local landed = false
  local lastLen = 0
  local lastSendEnabled = nil
  local preSendEnabled = nil
  local sampledPreSend = false
  for attempt = 1, 6 do
    sleep(0.25)
    local composer = findGeminiComposer(geminiWin)
    if composer then
      local val = tostring(composer:attributeValue("AXValue") or "")
      lastLen = #val
      local trimmed = val:gsub("%s+$", "")
      -- Primary check: the copied video URL is present (stable + distinctive).
      -- Fallback: the composer clearly holds pasted text (Gemini renders pasted
      -- URLs in ways that can hide the literal string from AXValue, so a non-empty
      -- composer after a confirmed Cmd+A/Cmd+V means the paste worked).
      local urlMatch = expectedUrl and expectedUrl ~= ""
        and val:find(expectedUrl, 1, true) ~= nil
      local cheapLanded = urlMatch or #trimmed >= 10
      -- The send-button state is only consulted when the cheap signals above are
      -- inconclusive. It is the one check here that can still cost a full
      -- accessibility-tree scan, and on the happy path (URL visible in the
      -- composer) it is pure overhead, so it is deliberately deferred.
      local sendEnabled = nil
      local sendTransitioned = false
      if not cheapLanded then
        sendEnabled = isGeminiSendEnabled(geminiWin)
        lastSendEnabled = sendEnabled
        if sampledPreSend then
          sendTransitioned = (sendEnabled == true and preSendEnabled ~= true)
        else
          preSendEnabled = sendEnabled
          sampledPreSend = true
        end
      end
      if cheapLanded or sendTransitioned then
        landed = true
        logLine(string.format(
          "paste verify: landed=true composerLen=%d urlMatch=%s sendEnabled=%s preSend=%s attempt=%d",
          #val, tostring(urlMatch), tostring(sendEnabled), tostring(preSendEnabled), attempt))
        if sendTransitioned and #trimmed < 10 and not urlMatch then
          logLine("paste verify: treating send-button enable transition as landed (chip-only paste)")
        end
        break
      end
    end
  end
  if not landed then
    logLine("paste did NOT land after polling (lastLen=" .. lastLen
      .. ", preSend=" .. tostring(preSendEnabled)
      .. ", lastSend=" .. tostring(lastSendEnabled) .. "); not submitting")
    return false
  end

  -- Submit. Prefer the AX "Send message" button (reliable); fall back to a
  -- global Return keystroke if the button can't be located. Gemini's send button
  -- reports AXEnabled=true the instant the paste lands, but pressing it that
  -- early is a no-op (its click handler isn't wired until the composer's input
  -- state settles), so give it a moment and retry, confirming the composer
  -- actually emptied after each press.
  local function composerEmpty()
    local c = findGeminiComposer(geminiWin)
    local value = c and c:attributeValue("AXValue")
    return type(value) == "string" and #value:gsub("%s+$", "") < 5
  end
  for attempt = 1, 3 do
    sleep(0.35)
    if not pressGeminiSendButton(geminiWin) then break end
    sleep(0.4)
    if composerEmpty() then
      logLine("submit confirmed empty composer on attempt " .. attempt)
      return true
    end
    logLine("submit attempt " .. attempt .. ": composer still non-empty, retrying")
  end

  if isWindowFocused(geminiWin) and findGeminiComposer(geminiWin) then
    sendKey({}, "return", "return")
    sleep(0.4)
    if composerEmpty() then return true end
  end
  logLine("submit: could not confirm send in the selected Gemini window")
  return false
end

-- Wall-clock start of the current flow, used only to report end-to-end latency.
local flowStartedAt = 0

-- Chromium keeps DOM focus wherever the user last clicked — the Aside AI
-- panel's composer, the address bar, a page input — and a synthetic keystroke
-- then never reaches the page's keydown handler (observed: after the Aside
-- handoff, the next trigger typed "]" into the panel composer and the copy
-- silently failed). Focus the page's web area first: it is the largest
-- AXWebArea in the window, and the walk is capped at chrome-level depth so it
-- never crawls the page's own accessibility tree.
local function focusPageArea(win)
  local axwin = hs.axuielement.windowElement(win)
  if not axwin then return false end
  local best, bestArea = nil, 0
  local function walk(el, depth)
    if not el or depth > 14 then return end
    local role = el:attributeValue("AXRole")
    if role == "AXWebArea" then
      local p, sz = el:attributeValue("AXPosition"), el:attributeValue("AXSize")
      local area = (p and sz) and (sz.w * sz.h) or 0
      if area > bestArea then best, bestArea = el, area end
      return
    end
    local kids = el:attributeValue("AXChildren")
    if kids then for _, k in ipairs(kids) do walk(k, depth + 1) end end
  end
  walk(axwin, 0)
  if not best then return false end
  local ok = pcall(function() best:setAttributeValue("AXFocused", true) end)
  logLine("page focus requested ok=" .. tostring(ok) .. " area=" .. tostring(bestArea))
  return ok
end

-- Both hotkeys use "]" to copy the hovered URL. Return an empty URL on
-- failure alongside the extension's title-beacon state for diagnostics.
local function copyHoveredUrl(ytWin, triggerLabel)
  -- Bring the browser to the front and WAIT until it's actually frontmost,
  -- otherwise our synthetic keystroke is delivered to whatever app currently
  -- owns key focus (most often this VS Code window) and the extension never
  -- sees it.
  local ytApp = ytWin:application()
  ytApp:activate(true)
  ytWin:focus()
  local focusDeadline = hs.timer.secondsSinceEpoch() + 0.6
  while hs.timer.secondsSinceEpoch() < focusDeadline do
    local front = hs.application.frontmostApplication()
    if front and front:bundleID() == ytApp:bundleID() then break end
    sleep(0.03)
  end
  sleep(0.05)
  local frontNow = hs.application.frontmostApplication()
  logLine("frontmost before " .. triggerLabel .. ": " .. (frontNow and frontNow:name() or "?"))
  focusPageArea(ytWin)

  -- content.js copies the hovered thumbnail's URL when it receives "]" and
  -- currently has a valid hoveredVideoUrl. That leg is racy on
  -- some browsers (notably Aside): the app-targeted keystroke or the page's
  -- focus/hover state sometimes isn't ready on the first attempt, so a single
  -- press + one-shot 2 s wait fails intermittently. Instead we RETRY: each
  -- attempt re-asserts focus, re-posts the hover-refresh jitter, re-sends the
  -- key, and waits a short window for the clipboard to change. Stop retrying
  -- if the extension reports that no video was hovered.
  --
  -- Why brackets and not Option+X/F19: as of 2026-07 Brave/macOS stopped
  -- delivering Option+X to the page at all, and synthetic F13-F20 are consumed
  -- by macOS as system/media-key events before Chromium sees a normal keydown.
  -- An unmodified printable key reliably reaches content.js. The keyStroke is
  -- explicitly targeted at ytApp (4th arg) rather than the global/unfocused
  -- form, which was observed to occasionally not reach the browser at all even
  -- when frontmost. macOS dispatches the copied URL itself; the extension's
  -- Gemini and Aside handoffs run only on Linux.
  local MAX_COPY_ATTEMPTS = 3
  local PER_ATTEMPT_WAIT = 0.9
  local copiedUrl = ""
  local beacon = "no-beacon"
  local legChangeBefore = hs.pasteboard.changeCount()

  for attempt = 1, MAX_COPY_ATTEMPTS do
    -- Re-assert the target window is frontmost + focused so the keystroke lands
    -- in the page's DOM rather than the browser chrome.
    ytApp:activate(true)
    ytWin:focus()
    -- Re-post the hover-refresh jitter: a mouseMoved at the cursor position
    -- makes the page fire mousemove -> mouseover on whatever is under the cursor
    -- (refreshing hoveredVideoUrl after window activation) WITHOUT moving the
    -- OS cursor. Two tiny events so the page sees a real movement delta.
    local mousePos = hs.mouse.absolutePosition()
    local et = hs.eventtap.event
    et.newMouseEvent(et.types.mouseMoved, hs.geometry.point(mousePos.x + 1, mousePos.y)):post(ytApp)
    sleep(0.02)
    et.newMouseEvent(et.types.mouseMoved, mousePos):post(ytApp)
    sleep(0.05)
    -- Snapshot before the keystroke: a synchronous copy may have completed
    -- by the time keyStroke returns, even when the text is the same URL.
    local changeBefore = hs.pasteboard.changeCount()
    local clipBefore = hs.pasteboard.getContents() or ""
    local titleBefore = ytWin:title()
    beacon = "no-beacon"
    hs.eventtap.keyStroke({}, "]", 0, ytApp)
    logLine(string.format("copy attempt %d/%d at %.0f,%.0f to %s", attempt, MAX_COPY_ATTEMPTS, mousePos.x, mousePos.y, ytApp:name()))
    -- Capture the content.js title beacon ("[CU:STATE]") DURING the wait: its
    -- TTL is short (~700 ms). STATE ∈ ok|null|execfail|asyncok|asyncfail.
    -- "no-beacon" means content.js never handled the event (not loaded / not on
    -- a youtube.com tab / orphaned after an extension update -> reload the tab).
    local deadline = hs.timer.secondsSinceEpoch() + PER_ATTEMPT_WAIT
    while hs.timer.secondsSinceEpoch() < deadline do
      if beacon == "no-beacon" then
        local title = ytWin:title()
        if title and title ~= titleBefore then
          beacon = title:match("%[CU:(%a+)%]") or "no-beacon"
        end
      end
      sleep(0.05)
      local changedNow = hs.pasteboard.changeCount() ~= changeBefore
      local cur = hs.pasteboard.getContents() or ""
      if cur:find("youtube%.com") and (changedNow or cur ~= clipBefore) then
        copiedUrl = cur
        break
      end
      -- Stop early once we know a retry can't help: hover was empty.
      if beacon == "null" then break end
    end

    if copiedUrl ~= "" or beacon == "null" then break end
    -- Otherwise the keystroke/beacon didn't land this attempt; fall through to
    -- retry (re-assert focus + re-send the trigger key).
  end
  logLine(string.format("copy-wait done: changed=%s len=%d beacon=%s",
    tostring(hs.pasteboard.changeCount() ~= legChangeBefore),
    #(hs.pasteboard.getContents() or ""), beacon))

  return copiedUrl, beacon
end

local function notifyCopyFailure(beacon)
  if beacon == "null" then
    notify("No thumbnail under cursor. Hover a video, then try again.")
  elseif beacon == "no-beacon" then
    notify("Extension didn't respond. Reload the YouTube tab (Cmd+R).")
  else
    notify("URL copy failed (beacon=" .. beacon .. "). Try again.")
  end
end

-- Option+A: hovered YouTube URL -> Gemini.
local function runFlowInner()
  flowStartedAt = hs.timer.secondsSinceEpoch()
  local youtubeWin = findYoutubeWindow()
  if not youtubeWin then
    notify("No YouTube window found in Brave, Chrome, or Aside")
    return
  end

  local copiedUrl, beacon = copyHoveredUrl(youtubeWin, "Option+A")
  if copiedUrl == "" then
    notifyCopyFailure(beacon)
    return
  end

  -- Keep YouTube frontmost briefly so the content.js "Copied!" bubble is seen
  -- before Gemini steals focus. Skipped when toastDwell is 0.
  if toastDwell > 0 then
    logLine(string.format("toast dwell %.2fs", toastDwell))
    sleep(toastDwell)
  end

  local geminiWin = findGeminiWindow()
  if not geminiWin then
    notify("Gemini window not found")
    return
  end

  local geminiApp = geminiWin:application()
  local gemTitle = geminiWin:title() or "?"
  logLine("gemini found: " .. geminiApp:name() .. " win=" .. gemTitle)

  -- Build payload and put it on clipboard BEFORE touching Gemini's focus,
  -- so the clipboard is ready the moment Cmd+V lands.
  local payload = copiedUrl .. pasteSuffix
  hs.pasteboard.setContents(payload)
  logLine("pasting payload len=" .. #payload)

  -- Gemini phase is fully autonomous: we do NOT bring Gemini to the front, so
  -- the user is free to keep working in whatever app they clicked to after the
  -- copy finished (~0.3s after Option+A). Both the paste (composer AXValue set)
  -- and the submit (send button AXPress) go through the accessibility API,
  -- which works on a background app without activation. Keystroke fallbacks
  -- (Cmd+V / Return) are only attempted when Gemini happens to be frontmost,
  -- so they can never leak into the app the user is now using.
  focusGeminiComposer(geminiWin)
  after(0.2, function()
    local ok2, err2 = pcall(function()
      local pasteOk = pasteAndSubmitToGemini(geminiWin, copiedUrl)
      if not pasteOk then
        notify("Gemini paste failed (see CopyURL.log)")
        return
      end
      after(0.3, function()
        hs.pasteboard.setContents(copiedUrl)
      end)
      logLine(string.format("flow complete in %.2fs",
        hs.timer.secondsSinceEpoch() - flowStartedAt))
      notify("Sent URL to " .. geminiApp:name())
    end)
    if not ok2 then
      logLine("gemini-paste ERROR: " .. tostring(err2))
      notify("Gemini step error - see log")
    end
  end)
end

-- ── Aside AI side panel (Option+Z) ───────────────────────────────────────────
-- Aside's "Ask Aside" panel is a tiptap/ProseMirror contenteditable inside the
-- browser window. Unlike Gemini (a separate app), it is reachable through the
-- same accessibility API, so the handoff is fully AX-driven:
--   1) open the panel with the toolbar's "Ask Aside" control if it is closed,
--   2) drop the auto-attached page chip unless it is the video being sent,
--   3) write the prompt into the composer (AXValue) and press Send.
-- Both macOS shortcuts use the same copy trigger for compatibility with older
-- installed extensions. Hammerspoon chooses where the copied prompt goes.
local asideAppName = "Aside"
local asideBundleId = "at.studio.AsideBrowser"

local function domClasses(el)
  local ok, v = pcall(function() return el:attributeValue("AXDOMClassList") end)
  if not ok or type(v) ~= "table" then return "" end
  local t = {}
  for _, c in ipairs(v) do t[#t + 1] = tostring(c) end
  return table.concat(t, " ")
end

-- The Aside window under the cursor. Option+Z only makes sense while hovering a
-- thumbnail in Aside, and the hover-refresh jitter needs the cursor inside that
-- window to produce a meaningful mousemove.
local function findAsideWindow()
  local app = hs.application.applicationsForBundleID(asideBundleId)[1]
    or hs.appfinder.appFromName(asideAppName)
  if not app then return nil end
  local p = hs.mouse.absolutePosition()
  for _, win in ipairs(hs.window.orderedWindows()) do
    local owner = win:application()
    if owner and owner:pid() == app:pid() and win:isStandard() and win:isVisible() then
      local f = win:frame()
      if p.x >= f.x and p.x < f.x + f.w and p.y >= f.y and p.y < f.y + f.h then
        return win
      end
    end
  end
  return nil
end

local function walkAsideTree(root, visit, strict)
  local seen = 0
  local function walk(el, depth)
    if not el then return end
    if seen >= 12000 then return true end
    if depth > 45 then return strict end
    seen = seen + 1
    local decision = visit(el, el:attributeValue("AXRole"))
    if decision == "prune" then return end
    if decision then return true end
    for _, child in ipairs(el:attributeValue("AXChildren") or {}) do
      if walk(child, depth + 1) then return true end
    end
  end
  return walk(root, 0)
end

local function asideWebUrl(el)
  local value = el:attributeValue("AXURL")
  if type(value) == "table" then value = value.url end
  return type(value) == "string" and value or ""
end

local function scanAsideUi(axwin, windowTitle)
  local ui = {}
  walkAsideTree(axwin, function(el, role)
    if role == "AXWebArea" then
      local url = asideWebUrl(el)
      if url:match("^https?://") then
        local title = axStr(el, "AXTitle")
        if title ~= "" and windowTitle:find(title, 1, true) then
          ui.pageTitle, ui.pageUrl = title, url
        end
        return "prune"
      end
    elseif role == "AXButton" and axStr(el, "AXDescription") == "Close side panel" then
      ui.closeBtn = el
    elseif role == "AXPopUpButton" and axStr(el, "AXDescription") == "Ask Aside" then
      ui.askBtn = el
    end
  end)
  return ui
end

-- Anchor the lookup at the panel's close control. Never scan from a common
-- ancestor of the panel and the page, where "Remove…" may be a page action.
local function scanAsidePanel(closeBtn, pageChipLabel)
  local root = closeBtn
  while root do
    root = root:attributeValue("AXParent")
    local role = root and root:attributeValue("AXRole")
    if not role or role == "AXWindow" or role == "AXApplication" then return nil end
    local panel, areas = {}, 0
    local ambiguous = walkAsideTree(root, function(el, childRole)
      if childRole == "AXWebArea" then
        areas = areas + 1
        if areas > 1 or asideWebUrl(el):match("^https?://") then return true end
      elseif childRole == "AXTextArea" and domClasses(el):find("ProseMirror", 1, true) then
        panel.composer = panel.composer or el
      elseif childRole == "AXButton" then
        local desc = axStr(el, "AXDescription")
        if desc == pageChipLabel then panel.chip = panel.chip or el
        elseif desc == "Send" then panel.send = panel.send or el end
      end
    end, true)
    if ambiguous then return nil end
    if panel.composer then return panel end
  end
end

local function videoIdOf(url)
  if not url then return "" end
  return url:match("[?&]v=([%w_-]+)") or url:match("youtu%.be/([%w_-]+)")
    or url:match("/shorts/([%w_-]+)") or url:match("/live/([%w_-]+)")
    or url:match("/embed/([%w_-]+)") or ""
end

-- The panel is open when its "Close side panel" button exists. Opening it goes
-- through the toolbar control rather than a keystroke, so it cannot be swallowed
-- by page focus.
local function ensureAsidePanel(axwin, windowTitle)
  local ui = scanAsideUi(axwin, windowTitle)
  if ui.closeBtn then return ui end
  if not ui.askBtn then
    logLine("aside: Ask Aside control not found")
    return ui
  end
  local pressed = pcall(function() ui.askBtn:performAction("AXPress") end)
  logLine("aside: opening panel ok=" .. tostring(pressed))
  for _ = 1, 3 do
    sleep(0.7)
    ui = scanAsideUi(axwin, windowTitle)
    if ui.closeBtn then break end
  end
  return ui
end

-- The panel auto-attaches the active tab as context. Keep that chip only when it
-- is the very video being sent; otherwise it would let the model read a page we
-- did not ask about (and the URL in the prompt already covers the video).
local function dropAsidePageChip(panel, wantedUrl, tabUrl)
  if not panel.chip then return true end
  local wantId = videoIdOf(wantedUrl)
  if wantId ~= "" and wantId == videoIdOf(tabUrl) then
    logLine("aside: keeping page chip (same video)")
    return true
  end
  local ok, pressed = pcall(function() return panel.chip:performAction("AXPress") end)
  local removed = ok and not not pressed
  logLine("aside: removed page chip ok=" .. tostring(removed))
  return removed
end

-- "Cleared" is defined against the payload we pasted, not against a placeholder:
-- the composer's empty-state AXValue differs between panel states ("Ask Aside a
-- task, @ for context" before the first message, "Reply, @ for context" after),
-- so matching placeholder text is unreliable.
local function asideComposerCleared(composer, probe)
  local value = composer:attributeValue("AXValue")
  return type(value) == "string" and not value:find(probe, 1, true)
end

local function waitForAsideComposerClear(composer, probe, attempts)
  for _ = 1, attempts do
    sleep(0.2)
    if asideComposerCleared(composer, probe) then return true end
  end
  return false
end

local function submitAsidePrompt(win, ui, url, payload)
  -- A draft can contain manual attachments too. Only remove a chip whose
  -- label matches the page title from this browser window.
  local pageChipLabel = ui.pageTitle and "Remove " .. ui.pageTitle
  local panel = scanAsidePanel(ui.closeBtn, pageChipLabel)
  for _ = 1, 10 do
    if panel then break end
    sleep(0.2)
    panel = scanAsidePanel(ui.closeBtn, pageChipLabel)
  end
  if not panel then
    logLine("aside: composer not found inside target panel")
    return false
  end
  if not dropAsidePageChip(panel, url, ui.pageUrl) then return false end
  local composer = panel.composer

  pcall(function() composer:setAttributeValue("AXFocused", true) end)
  local okSet, changed = pcall(function() return composer:setAttributeValue("AXValue", payload) end)
  local pasted = okSet and not not changed
  logLine("aside: AXValue set ok=" .. tostring(pasted) .. " len=" .. #payload)
  if not pasted then
    -- Cmd+A / Cmd+V fallback: only safe while Aside owns the keyboard focus.
    if not isWindowFocused(win) then
      logLine("aside: AXValue failed and target window not focused; not sending Cmd+V")
      return false
    end
    sendKey({ "cmd" }, "a", "cmd+a")
    sleep(0.05)
    if not isWindowFocused(win) then return false end
    sendKey({ "cmd" }, "v", "cmd+v")
  end

  local probe = videoIdOf(url)
  if probe == "" then probe = payload:sub(1, 20) end
  local landed = false
  for attempt = 1, 8 do
    sleep(0.2)
    local val = axStr(composer, "AXValue")
    if val:find(probe, 1, true) then
      landed = true
      logLine("aside paste verify: landed attempt=" .. attempt .. " len=" .. #val)
      break
    end
  end
  if not landed then
    logLine("aside: paste did not land")
    return false
  end

  -- The panel can re-attach the tab after paste. Reacquire it inside the same
  -- window before removing a chip or submitting.
  sleep(0.25)
  panel = scanAsidePanel(ui.closeBtn, pageChipLabel)
  if not panel or not dropAsidePageChip(panel, url, ui.pageUrl) then return false end
  composer = panel.composer

  -- Return is reliable only while this exact browser window has focus.
  -- Never activate it again or send a global keystroke after the user switches.
  if isWindowFocused(win) then
    pcall(function() composer:setAttributeValue("AXFocused", true) end)
    sleep(0.25)
    if isWindowFocused(win) then
      hs.eventtap.keyStroke({}, "return", 0, win:application())
      if waitForAsideComposerClear(composer, probe, 8) then
        logLine("aside: submit confirmed via Return")
        return true
      end
    end
  end

  panel = scanAsidePanel(ui.closeBtn, pageChipLabel)
  if panel and asideComposerCleared(panel.composer, probe) then return true end
  if panel and panel.send and axStr(panel.composer, "AXValue"):find(probe, 1, true) then
    composer = panel.composer
    local pressed = pcall(function() panel.send:performAction("AXPress") end)
    logLine("aside: Return did not clear composer; send AXPress ok=" .. tostring(pressed))
    if waitForAsideComposerClear(composer, probe, 10) then
      logLine("aside: submit confirmed via AXPress")
      return true
    end
  end
  logLine("aside: composer still non-empty after send")
  return false
end

local function runAsideFlowInner()
  flowStartedAt = hs.timer.secondsSinceEpoch()
  local asideWin = findAsideWindow()
  if not asideWin then
    notify("Hover a video in Aside, then press Option+Z")
    return
  end

  -- Use "]" so older installed extension builds can still copy the URL.
  local copiedUrl, beacon = copyHoveredUrl(asideWin, "Option+Z")
  if copiedUrl == "" then
    notifyCopyFailure(beacon)
    return
  end

  local axwin = hs.axuielement.windowElement(asideWin)
  if not axwin then
    notify("Aside accessibility unavailable")
    return
  end

  local ui = ensureAsidePanel(axwin, asideWin:title() or "")
  if not ui.closeBtn then
    notify("Aside side panel did not open")
    return
  end

  local payload = copiedUrl .. pasteSuffix
  hs.pasteboard.setContents(payload)
  logLine("aside: pasting payload len=" .. #payload)

  local ok2, err2 = pcall(function()
    if not submitAsidePrompt(asideWin, ui, copiedUrl, payload) then
      notify("Aside paste failed (see CopyURL.log)")
      return
    end
    after(0.3, function() hs.pasteboard.setContents(copiedUrl) end)
    logLine(string.format("aside flow complete in %.2fs",
      hs.timer.secondsSinceEpoch() - flowStartedAt))
    notify("Sent URL to Aside")
  end)
  if not ok2 then
    logLine("aside-flow ERROR: " .. tostring(err2))
    notify("Aside step error - see log")
  end
end

-- Paste-only path for automated testing: skips the YouTube hover+copy phase and
-- exercises only the Aside panel handoff (open panel, drop chip, paste, Send).
local function runAsidePasteOnlyTest()
  local app = hs.application.applicationsForBundleID(asideBundleId)[1]
    or hs.appfinder.appFromName(asideAppName)
  local win = app and (app:mainWindow() or app:focusedWindow())
  if not win then
    notify("Aside window not found")
    return
  end
  local clipboardBefore = hs.pasteboard.getContents() or ""
  local fakeUrl = "https://www.youtube.com/watch?v=aqz-KE-bpKQ"
  local axwin = hs.axuielement.windowElement(win)
  if not axwin then
    notify("Aside accessibility unavailable")
    return
  end
  local ui = ensureAsidePanel(axwin, win:title() or "")
  if not ui.closeBtn then
    notify("Aside side panel did not open")
    return
  end
  local payload = fakeUrl .. pasteSuffix
  hs.pasteboard.setContents(payload)
  logLine("aside-paste-test payload len=" .. #payload)
  if submitAsidePrompt(win, ui, fakeUrl, payload) then
    notify("aside-paste-test sent")
  else
    notify("aside-paste-test failed (see CopyURL.log)")
  end
  hs.pasteboard.setContents(clipboardBefore)
end

local lastFlowAt = 0
local function runFlowWith(label, inner)
  -- Debounce: a single press kicks off ~1-3 s of work during which the clipboard
  -- is mutated. A second press inside that window would race on the clipboard
  -- and could corrupt the payload the first run is about to paste, so ignore
  -- presses that arrive within 2 s of the previous one. Both hotkeys share the
  -- counter because they share the clipboard.
  local now = hs.timer.secondsSinceEpoch()
  if now - lastFlowAt < 2.0 then
    logLine(string.format("%s ignored (debounce): %.2fs since last", label, now - lastFlowAt))
    return
  end
  lastFlowAt = now
  print("[CopyURL] " .. label .. " fired at " .. os.date("%H:%M:%S"))
  notify(label .. " fired")
  local ok, err = pcall(inner)
  if not ok then
    logLine(label .. " ERROR: " .. tostring(err))
    notify(label .. " error - see log")
  end
end

local function runFlow() runFlowWith("Option+A", runFlowInner) end
local function runAsideFlow() runFlowWith("Option+Z", runAsideFlowInner) end

-- Paste-only path for automated testing: skips the YouTube hover+copy phase,
-- puts a fake URL on the clipboard, and exercises only the Gemini focus+paste.
local function runPasteOnlyTest()
  logLine("runPasteOnlyTest start")
  local fakeUrl = "https://www.youtube.com/watch?v=TESTID_" .. os.date("%H%M%S")
  hs.pasteboard.setContents(fakeUrl)
  local geminiWin = findGeminiWindow()
  if not geminiWin then
    notify("Gemini window not found")
    return
  end
  local payload = fakeUrl .. pasteSuffix
  hs.pasteboard.setContents(payload)
  logLine("paste-test payload len=" .. #payload .. " url=" .. fakeUrl)
  -- Background paste (mirrors runFlowInner): do not activate Gemini to front,
  -- so the test also exercises the no-frontmost path.
  focusGeminiComposer(geminiWin)
  after(0.2, function()
    if pasteAndSubmitToGemini(geminiWin, fakeUrl) then
      after(0.3, function() hs.pasteboard.setContents(fakeUrl) end)
      notify("paste-test sent")
    else
      notify("paste-test failed (see CopyURL.log)")
    end
  end)
end

hs.hotkey.bind(hotkey, geminiKey, runFlow)
hs.hotkey.bind(hotkey, asideKey, runAsideFlow)

-- Enable `osascript -e 'tell application "Hammerspoon" to execute lua code "..."'`
hs.allowAppleScript(true)

-- Auto-reload this file when it changes on disk.
configWatcher = hs.pathwatcher.new(os.getenv("HOME") .. "/.hammerspoon/", function()
  hs.reload()
end):start()

-- URL-triggered hooks for automated testing (no Accessibility needed):
--   open hammerspoon://copyurl-test        -> runs runFlow() (Gemini)
--   open hammerspoon://copyurl-test-aside  -> runs runAsideFlow() (Aside panel)
--   open hammerspoon://copyurl-test-aside-paste -> Aside panel only, fake URL
--   open hammerspoon://copyurl-reload      -> reloads this config
hs.urlevent.bind("copyurl-test", function() logLine("url-event: copyurl-test"); runFlow() end)
hs.urlevent.bind("copyurl-test-aside", function() logLine("url-event: copyurl-test-aside"); runAsideFlow() end)
hs.urlevent.bind("copyurl-test-aside-paste", function() logLine("url-event: copyurl-test-aside-paste"); runAsidePasteOnlyTest() end)
hs.urlevent.bind("copyurl-test-paste", function() logLine("url-event: copyurl-test-paste"); runPasteOnlyTest() end)
hs.urlevent.bind("copyurl-reload", function() logLine("url-event: copyurl-reload"); hs.reload() end)

logLine("config loaded; version=" .. CONFIG_VERSION .. "; Option+A (Gemini) + Option+Z (Aside) bound")
notify("CopyURL " .. CONFIG_VERSION)

-- =========================================================================
-- Ctrl + mouse wheel = zoom  (Windows-style page zoom)
-- -------------------------------------------------------------------------
-- On this machine Karabiner swaps physical left_control -> left_command, so a
-- physical Ctrl press reaches macOS/Hammerspoon as the Cmd flag. Browsers zoom
-- the page with Cmd+= / Cmd+- (which the user already triggers via "Ctrl"+/-).
-- Here we catch Cmd + scroll-wheel and translate each wheel notch into a zoom
-- keystroke, consuming the scroll so the page does not also scroll.
--   wheel up   -> Cmd+=  (zoom in)
--   wheel down -> Cmd+-  (zoom out)
-- If the direction feels reversed, swap "=" and "-" below.
-- =========================================================================
local function scrollZoomIsModifier(flags)
  -- Only the Cmd flag (== physical Ctrl after the swap). Ignore other big
  -- modifiers so we never hijack Cmd+Shift+scroll etc.
  return flags.cmd and not flags.ctrl and not flags.alt and not flags.fn
end

zoomScrollTap = hs.eventtap.new({ hs.eventtap.event.types.scrollWheel }, function(e)
  local flags = e:getFlags()
  if not scrollZoomIsModifier(flags) then
    return false
  end
  local dy = e:getProperty(hs.eventtap.event.properties.scrollWheelEventDeltaAxis1)
  if dy == 0 then
    return true
  end
  if dy > 0 then
    hs.eventtap.keyStroke({ "cmd" }, "=", 0)   -- zoom in
  else
    hs.eventtap.keyStroke({ "cmd" }, "-", 0)   -- zoom out
  end
  return true  -- swallow the original scroll so the page doesn't scroll too
end)
zoomScrollTap:start()
logLine("ctrl-scroll-zoom tap started (enabled=" .. tostring(zoomScrollTap:isEnabled()) .. ")")
