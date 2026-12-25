-- Live dictation: press the hotkey (or tap the trackpad with four fingers),
-- talk, press it to stop. Text appears in a small overlay as you speak. At stop it
-- is copied to the clipboard (output = "clipboard", the default), or pasted
-- into the app that had focus when you started (output = "paste").
--
-- How it works:
--   * One ffmpeg records the microphone as 16 kHz mono PCM and writes it in
--     0.2 s chunk files. We read each chunk as soon as the next one exists,
--     delete it, and feed it to the segmenter (dictate-core.lua), which cuts
--     the audio at short pauses. Nothing else of the recording is stored.
--   * One whisper-server (whisper.cpp) per session, on 127.0.0.1 and a random
--     port, keeps the model loaded. Each closed segment is written to a small
--     WAV, sent to it with curl, and deleted when its text is in (final text,
--     white). While a segment is still open, it is re-sent about every 1.5 s
--     for a preview (interim text, grey), skipped while a request is busy.
--   * At stop the stop sound plays at once, the overlay goes, and the final
--     text so far is copied, marked pending. The rest is transcribed in the
--     background with no deadline: every segment is waited for. Only a real
--     failure (whisper-server gone, a segment failing three times) ends it
--     early; then the alert says so and the unfinished audio is kept in
--     ~/Library/Application Support/dictate/ so it can be redone.
--   * Late insert (lateInsert = true): while the rest is pending, a Cmd+V of
--     the pending text is noticed (the key goes through untouched) and the
--     spot is remembered: app, window, focused element and the pasted range.
--     When the full text is in, the missing words are put in right there,
--     through accessibility without moving focus, or else by focusing that
--     window (AeroSpace), pasting, and focusing back. If that spot cannot be
--     proven to be the same one, or it is a password field, nothing is typed:
--     the full text goes on the clipboard instead. Not pasted yet: the full
--     text simply replaces the clipboard.
--
-- Audio never leaves the machine: the server only listens on 127.0.0.1.
-- Everything runs through hs.task/hs.timer so the main thread never blocks.
--
-- One-time setup: ffmpeg inherits Hammerspoon's privacy permissions, so macOS
-- asks to grant Hammerspoon Microphone access on the first recording. Until
-- it is granted, ffmpeg records silence and you get "Nothing heard".
local core = require("dictate-core")

local M = {}

local MAX_SECONDS = 86400 -- 24 h safety stop
local MIN_FREE_BYTES = 2 * 1024 ^ 3 -- stop below 2 GiB free
local CHUNK_SECONDS = 0.2
local POLL_SECONDS = 0.1
local STALL_SECONDS = 10 -- no audio for this long: the mic is gone
local FIRST_AUDIO_SECONDS = 30 -- the first chunk may wait on the permission prompt
local KILL_AFTER_SECONDS = 1.5 -- ffmpeg that ignores SIGINT this long is killed
local FINAL_ATTEMPTS = 3 -- a segment whose request fails this often is given up (audio kept)
local SERVER_BACK_SECONDS = 30 -- after a failed request: how long whisper-server may take to answer again
local PASTE_SETTLE_SECONDS = 0.25 -- after Cmd+V: when to read where the paste landed
local FOCUS_WAIT_SECONDS = 1.5 -- late insert: how long the target window may take to get focus
local PASTE_LAND_SECONDS = 0.3 -- late insert: time for the app to take our Cmd+V before focus moves back
local PENDING_TYPE = "org.hammerspoon.dictate.pending" -- marks the pending text on the clipboard
local SERVER_READY_SECONDS = 120
local REQUEST_MAX_SECONDS = 120
local PROMPT_CHARS = 200
local INTERIM_TAIL_SECONDS = 10 -- an interim covers at most the last 10 s of the open segment
local OVERLAY_CHARS = 320
local PIDFILE = "ffmpeg.pid" -- in the session dir: the pid of its ffmpeg
local DIR_PREFIX = "hs-dictate-" -- temp dirs, and in every child's argv (see sweep)
-- pkill -f pattern for those children: one of our binaries, and a session
-- name (DIR_PREFIX, a time and 16 hex digits) somewhere in its arguments, so
-- a shell or editor that merely mentions "hs-dictate-" is left alone.
local SWEEP_PATTERN = "^[^ ]*(ffmpeg|whisper-server|curl)[^ ]* .*hs-dictate-[0-9]+-[0-9a-f]{16}"

local cfg
local session -- the session recording (or starting), or nil
local finishing = {} -- sessions stopped and still transcribing, as a set
local pasteTap -- watches for Cmd+V while some transcript is pending
local selfPasting = false -- our own Cmd+V is not the user's paste
local ready = false -- the start-up sweep has finished
local tapWatcher, sweepTask
local pasteTimer, pasteRestoreTimer -- referenced so they are not collected
local pasteSaved -- the clipboard to restore while pasteRestoreTimer is pending
local toggleTimer -- luacheck: ignore 231 (kept only so the timer is not collected)
-- ^ the deferred toggle from the trackpad tap
local sounds = {}

local function log(fmt, ...)
  print("dictate: " .. string.format(fmt, ...))
end

-- Runs fn(...) and logs, instead of raising, any error. Every callback and
-- every cleanup step goes through it, so one failure never skips the rest.
local function guard(what, fn, ...)
  local ok, err = xpcall(fn, debug.traceback, ...)
  if not ok then
    log("error in %s: %s", what, tostring(err))
  end
  return ok
end

local function now()
  return hs.timer.secondsSinceEpoch()
end

local function tmpRoot()
  local dir = hs.fs.temporaryDirectory()
  if not dir or dir == "" then
    return nil
  end
  if dir:sub(-1) ~= "/" then
    dir = dir .. "/"
  end
  return dir
end

local function removeTree(dir)
  local ok, iter, state = pcall(hs.fs.dir, dir)
  if ok and iter then
    for file in iter, state do
      if file ~= "." and file ~= ".." then
        os.remove(dir .. "/" .. file)
      end
    end
  end
  hs.fs.rmdir(dir)
end

local function writeFile(path, data)
  local f = io.open(path, "wb")
  if not f then
    return false
  end
  local ok = f:write(data)
  f:close()
  return ok ~= nil
end

local function play(name)
  if cfg.sounds and sounds[name] then
    sounds[name]:stop()
    sounds[name]:play()
  end
end

-- ---------------------------------------------------------------------------
-- Tasks and timers tracked per session, so cleanup can stop all of them.

-- hs.task has no kill9 (Hammerspoon 1.1.1 offers terminate, interrupt, pause
-- and resume), so a SIGKILL goes by pid. The pid is still ours: a child that
-- has exited stays a zombie until hs.task reaps it, and isRunning() is
-- checked first. Calling task:kill9() raised an error that guard() swallowed,
-- which left one whisper-server (about 1.75 GB) behind after every session.
local function killTask(task)
  if not task:isRunning() then
    return
  end
  local pid = task:pid()
  if pid and pid > 1 and pid == math.floor(pid) then
    hs.execute(string.format("/bin/kill -KILL %d", pid))
  else
    task:terminate()
  end
end

local function spawn(s, bin, args, onExit, onStream)
  local task
  local function exited(code, out, err)
    s.tasks[task] = nil
    if not s.dead then
      guard("task exit", onExit, code, out or "", err or "")
    end
  end
  if onStream then
    task = hs.task.new(bin, exited, function(_, out, err)
      if not s.dead then
        guard("task output", onStream, out or "", err or "")
      end
      return true
    end, args)
  else
    task = hs.task.new(bin, exited, args)
  end
  if not task then
    return nil
  end
  s.tasks[task] = true
  if not task:start() then
    s.tasks[task] = nil
    return nil
  end
  return task
end

local function after(s, seconds, fn)
  local timer
  timer = hs.timer.doAfter(seconds, function()
    s.timers[timer] = nil
    if not s.dead then
      guard("timer", fn)
    end
  end)
  s.timers[timer] = true
  return timer
end

local function every(s, seconds, fn)
  local timer = hs.timer.doEvery(seconds, function()
    if not s.dead then
      guard("timer", fn)
    end
  end)
  s.timers[timer] = true
  return timer
end

local function cancel(s, timer)
  if timer then
    timer:stop()
    s.timers[timer] = nil
  end
end

-- ---------------------------------------------------------------------------
-- Overlay: a floating, non-activating panel near the bottom of the screen.

local function newOverlay()
  local screen = hs.screen.mainScreen():frame()
  local w = math.min(900, math.floor(screen.w * 0.6))
  local h = 150
  local c = hs.canvas.new({
    x = screen.x + math.floor((screen.w - w) / 2),
    y = screen.y + screen.h - h - 60,
    w = w,
    h = h,
  })
  c:level(hs.canvas.windowLevels.overlay)
  c:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle" })
  c:clickActivating(false)
  c:appendElements({
    {
      type = "rectangle",
      action = "fill",
      fillColor = { white = 0.08, alpha = 0.85 },
      roundedRectRadii = { xRadius = 12, yRadius = 12 },
    },
    {
      type = "circle",
      action = "fill",
      center = { x = 22, y = 22 },
      radius = 6,
      fillColor = { red = 1, green = 0.2, blue = 0.2, alpha = 1 },
    },
    {
      type = "text",
      frame = { x = 36, y = 12, w = w - 52, h = 20 },
      text = "",
      textColor = { white = 0.75, alpha = 1 },
      textSize = 13,
    },
    {
      type = "text",
      frame = { x = 16, y = 38, w = w - 32, h = h - 48 },
      text = "",
    },
  })
  c:show()
  return c
end

local function renderNow(s)
  if not s.overlay then
    return
  end
  local status
  if s.state == "recording" then
    status = core.formatElapsed(now() - s.startedAt)
    if not s.server.ready then
      status = status .. "  ·  loading model…"
    end
  else
    status = "Finishing…"
  end
  s.overlay[3].text = status
  s.overlay[2].fillColor = s.state == "recording" and { red = 1, green = 0.2, blue = 0.2, alpha = 1 }
    or { white = 0.6, alpha = 1 }

  local segs = s.segs
  local final, interim = core.displayText(segs, OVERLAY_CHARS)
  local font = { size = 17 }
  local text = hs.styledtext.new(final, { font = font, color = { white = 1, alpha = 1 } })
    .. hs.styledtext.new(interim, { font = font, color = { white = 0.6, alpha = 1 } })
  if final == "" and interim == "" then
    text = hs.styledtext.new(s.state == "recording" and "Listening…" or "", {
      font = font,
      color = { white = 0.6, alpha = 1 },
    })
  end
  s.overlay[4].text = text
end

-- A drawing error must never stop the session from finishing.
local function render(s)
  guard("render", renderNow, s)
end

-- ---------------------------------------------------------------------------
-- whisper-server

local function transcribe(s, wavPath, prompt, speechFrames, done)
  local args = {
    "-sS", "--max-time", tostring(REQUEST_MAX_SECONDS),
    "-F", "file=@" .. wavPath,
    "--form-string", "response_format=json",
    "--form-string", "temperature=0.0",
    "--form-string", "language=" .. cfg.language,
  }
  if prompt and prompt ~= "" then
    table.insert(args, "--form-string")
    table.insert(args, "prompt=" .. prompt)
  end
  table.insert(args, s.server.url)
  local task = spawn(s, cfg.curl, args, function(code, out, err)
    if code ~= 0 then
      log("curl failed (%d): %s", code, err)
      done(nil, true)
      return
    end
    local ok, body = pcall(hs.json.decode, out)
    if not ok or type(body) ~= "table" or type(body.text) ~= "string" then
      log("whisper-server error: %s", out)
      done(nil, true)
      return
    end
    done(core.transcript(body.text, speechFrames), false)
  end)
  if not task then
    log("could not start curl")
    done(nil, true)
  end
end

local pumpFinal, maybeFinish, abort

-- The always-on whisper-server (a launchd agent, see home.nix): nothing to
-- start or stop, only wait until it answers /health. It is not in s.tasks, so
-- cleanup leaves it running, and its argv has no session name, so the sweep
-- leaves it alone too.
local function useSharedServer(s)
  s.server.url = cfg.serverUrl .. "/inference"
  s.server.health = cfg.serverUrl .. "/health"
  s.server.ready = false
  local started = now()
  local function poll()
    if s.dead then
      return
    end
    if now() - started > SERVER_READY_SECONDS then
      log("whisper-server at %s not ready after %d s", cfg.serverUrl, SERVER_READY_SECONDS)
      abort(s, "the whisper-server service is not running")
      return
    end
    local check = spawn(s, cfg.curl, {
      "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "2",
      cfg.serverUrl .. "/health",
    }, function(_, out)
      if out == "200" then
        s.server.ready = true
        log("whisper-server ready in %.2f s", now() - started)
        render(s)
        pumpFinal(s)
      else
        after(s, 0.25, poll)
      end
    end)
    if not check then
      after(s, 0.25, poll)
    end
  end
  poll()
end

local function startServer(s)
  if cfg.serverUrl then
    useSharedServer(s)
    return
  end
  s.server.attempts = s.server.attempts + 1
  local port = math.random(20000, 60999)
  local path = "/" .. s.name .. "/inference"
  s.server.url = string.format("http://127.0.0.1:%d%s", port, path)
  s.server.health = string.format("http://127.0.0.1:%d/health", port)
  s.server.ready = false
  local started = now()
  local task
  task = spawn(s, cfg.whisperServer, {
    "--host", "127.0.0.1",
    "--port", tostring(port),
    "--inference-path", path,
    "-m", cfg.model,
    "-l", cfg.language,
    "-nt",
  }, function(code, _, err)
    if s.server.task ~= task then
      return
    end
    s.server.task = nil
    s.server.ready = false
    log("whisper-server exited %d: %s", code, err:sub(-400))
    -- A port already taken, or a crash: try again a few times.
    if s.server.attempts < 4 then
      startServer(s)
    else
      abort(s, "whisper-server keeps failing")
    end
  end, function() end)
  if not task then
    abort(s, "could not start whisper-server")
    return
  end
  s.server.task = task

  local function poll()
    if s.dead or s.server.task ~= task then
      return
    end
    if now() - started > SERVER_READY_SECONDS then
      log("whisper-server not ready after %d s", SERVER_READY_SECONDS)
      killTask(task)
      return
    end
    local check = spawn(s, cfg.curl, {
      "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "2",
      string.format("http://127.0.0.1:%d/health", port),
    }, function(_, out)
      if s.server.task ~= task then
        return
      end
      if out == "200" then
        s.server.ready = true
        log("whisper-server ready in %.1f s", now() - started)
        render(s)
        pumpFinal(s)
      else
        after(s, 0.25, poll)
      end
    end)
    if not check then
      after(s, 0.25, poll)
    end
  end
  after(s, 0.25, poll)
end

-- Where audio that could not be transcribed is kept, so it can be redone:
-- outside the temp dir, which cleanup and the start-up sweep remove.
local function keepDir(s)
  if not s.keptDir then
    local dir = string.format("%s/Library/Application Support/dictate/%s", os.getenv("HOME") or "", s.name)
    local _, ok = hs.execute(string.format("/bin/mkdir -p -m 700 '%s'", dir:gsub("'", "'\\''")))
    if not ok then
      log("could not create %s", dir)
      return nil
    end
    s.keptDir = dir
  end
  return s.keptDir
end

-- Moves a segment's WAV into the keep dir. Counts it as lost text either way.
local function keepAudio(s, job)
  s.lost = s.lost + 1
  local dir = keepDir(s)
  if not dir then
    return
  end
  local dest = string.format("%s/segment-%03d.wav", dir, job.k)
  if not os.rename(job.wav, dest) then
    local f = io.open(job.wav, "rb")
    if f then
      writeFile(dest, f:read("a"))
      f:close()
    end
  end
  log("kept the audio of segment %d in %s", job.k, dest)
end

-- After a failed request: waits until whisper-server answers /health again
-- (launchd restarts the shared one), for up to SERVER_BACK_SECONDS.
local function waitForServer(s, done)
  s.waiting = true
  local started = now()
  local function poll()
    if now() - started > SERVER_BACK_SECONDS then
      s.waiting = false
      done(false)
      return
    end
    if not s.server.ready or not s.server.health then
      after(s, 0.5, poll)
      return
    end
    local check = spawn(s, cfg.curl, {
      "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "2", s.server.health,
    }, function(_, out)
      if out == "200" then
        s.waiting = false
        done(true)
      else
        after(s, 0.5, poll)
      end
    end)
    if not check then
      after(s, 0.5, poll)
    end
  end
  poll()
end

-- Closed segments are transcribed one at a time, in order, so each can be
-- given the text before it as a prompt. There is no deadline: a segment stays
-- first in the queue until its text is in. A failed request is retried once
-- whisper-server answers again, up to FINAL_ATTEMPTS times; after that, or
-- once the server is gone for good, the audio is kept instead.
pumpFinal = function(s)
  if s.finalBusy or s.waiting or #s.queue == 0 then
    return
  end
  if s.serverGone then
    while #s.queue > 0 do
      keepAudio(s, table.remove(s.queue, 1))
    end
    maybeFinish(s)
    return
  end
  if not s.server.ready then
    return
  end
  local job = s.queue[1]
  s.finalBusy = true
  s.current = job
  transcribe(s, job.wav, core.prompt(s.segs, PROMPT_CHARS), job.speech, function(text, failed)
    s.finalBusy = false
    s.current = nil
    if failed then
      job.attempts = (job.attempts or 0) + 1
      if not s.serverGone and job.attempts < FINAL_ATTEMPTS then
        log("segment %d failed (attempt %d); waiting for whisper-server", job.k, job.attempts)
        waitForServer(s, function(back)
          if not back then
            log("whisper-server did not answer for %d s", SERVER_BACK_SECONDS)
            abort(s, "whisper-server stopped answering") -- stops recording too
            return
          end
          pumpFinal(s)
          maybeFinish(s)
        end)
        return
      end
      table.remove(s.queue, 1)
      keepAudio(s, job)
    else
      table.remove(s.queue, 1)
      os.remove(job.wav)
      s.segs[job.k].final = text or ""
    end
    render(s)
    pumpFinal(s)
    maybeFinish(s)
  end)
end

-- The open segment, re-sent for a preview. Only its last INTERIM_TAIL_SECONDS
-- are sent, so one request stays short. It is skipped while any request, or a
-- final waiting its turn, is busy, so a final goes next. whisper-server runs
-- one inference at a time: a final that comes due while an interim is already
-- running still waits for that interim (about a second or two at most).
local function interim(s)
  if s.state ~= "recording" or s.interimBusy or s.finalBusy or #s.queue > 0 or not s.server.ready then
    return
  end
  if not s.seg:hasSpeech() then
    return
  end
  local pcm, speech = s.seg:open()
  local tailBytes = INTERIM_TAIL_SECONDS * core.SAMPLE_RATE * 2
  if #pcm > tailBytes then
    pcm = pcm:sub(-tailBytes)
  end
  local seg = s.segs[#s.segs] -- this entry, even if a cut replaces it meanwhile
  s.interimCount = s.interimCount + 1
  local wav = string.format("%s/interim-%d.wav", s.dir, s.interimCount)
  if not writeFile(wav, core.wav(pcm)) then
    return
  end
  s.interimBusy = true
  transcribe(s, wav, core.prompt(s.segs, PROMPT_CHARS), speech, function(text)
    os.remove(wav)
    s.interimBusy = false
    -- A failed preview (nil) keeps the last good one for the deadline fallback.
    if text and not seg.final then
      seg.interim = text
      render(s)
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Audio

local function closeSegment(s, cut)
  local k = #s.segs -- the open segment's entry
  if not cut.keep then
    s.segs[k] = {} -- nothing said: a fresh entry for the next segment
    return
  end
  local wav = string.format("%s/seg-%d.wav", s.dir, k)
  if not writeFile(wav, core.wav(cut.pcm)) then
    log("could not write %s: its audio is lost", wav)
    s.lost = s.lost + 1
    s.segs[k].final = s.segs[k].interim or ""
  else
    table.insert(s.queue, { k = k, wav = wav, speech = cut.speechFrames })
  end
  s.segs[k + 1] = {}
  pumpFinal(s)
end

local function chunkPath(s, n)
  return string.format("%s/chunk-%08d.pcm", s.dir, n)
end

-- Reads every finished chunk (one is finished once the next exists, or once
-- ffmpeg has exited), deletes it and feeds it to the segmenter.
local function readChunks(s, all)
  while true do
    local path = chunkPath(s, s.nextChunk)
    if not all and not hs.fs.attributes(chunkPath(s, s.nextChunk + 1)) then
      return
    end
    local f = io.open(path, "rb")
    if not f then
      return
    end
    local data = f:read("a")
    f:close()
    os.remove(path)
    s.nextChunk = s.nextChunk + 1
    s.lastAudioAt = now()
    for _, cut in ipairs(s.seg:push(data)) do
      closeSegment(s, cut)
    end
  end
end

-- ---------------------------------------------------------------------------
-- Session

local stopPasteWatch

-- Ends the session for good. Every step is guarded, so the overlay is gone
-- and the session is forgotten afterwards even if killing a task or stopping
-- a timer throws.
local function cleanup(s)
  if s.dead then
    return
  end
  s.dead = true
  guard("cleanup tasks", function()
    for task in pairs(s.tasks) do
      guard("kill task", function()
        killTask(task)
      end)
    end
  end)
  s.tasks = {}
  guard("cleanup timers", function()
    for timer in pairs(s.timers) do
      guard("stop timer", timer.stop, timer)
    end
  end)
  s.timers = {}
  if s.overlay then
    local overlay = s.overlay
    s.overlay = nil
    guard("delete overlay", function()
      overlay:delete()
    end)
  end
  if s.dir then
    guard("remove temp dir", removeTree, s.dir)
  end
  if session == s then
    session = nil
  end
  finishing[s] = nil
  if selfPasting == s then
    selfPasting = false
  end
  guard("paste watch", stopPasteWatch)
end

local function pasteText(text)
  -- A restore still pending holds the real clipboard; don't save our own text.
  if not pasteRestoreTimer then
    pasteSaved = hs.pasteboard.readAllData()
  end
  hs.pasteboard.setContents(text)
  hs.eventtap.keyStroke({ "cmd" }, "v", 0)
  if pasteRestoreTimer then
    pasteRestoreTimer:stop()
  end
  pasteRestoreTimer = hs.timer.doAfter(1, function()
    pasteRestoreTimer = nil
    local saved = pasteSaved
    pasteSaved = nil
    if saved and next(saved) then
      hs.pasteboard.writeAllData(saved)
    else
      hs.pasteboard.clearContents()
    end
  end)
end

-- Paste into the window (or app) that had focus when dictation started.
local function pasteInto(s, text)
  local win, app = s.window, s.app
  if win and win:isStandard() and win:application() then
    win:focus()
  elseif app and app:isRunning() then
    app:activate()
  end
  if pasteTimer then
    pasteTimer:stop()
  end
  pasteTimer = hs.timer.doAfter(0.2, function()
    pasteTimer = nil
    pasteText(text)
  end)
end

-- Writes the whole transcript to the clipboard, once, and says so. The old
-- clipboard is not restored (clipboard history keeps it). Empty text leaves
-- the clipboard alone.
local function copyText(text, missing)
  if text == "" then
    hs.alert.show("Nothing heard")
    return
  end
  hs.pasteboard.setContents(text)
  hs.alert.show(core.copiedMessage(text) .. (missing and " (last few words may be missing)" or ""), 2)
end

-- The segments whose final text is not in yet: queued, being transcribed, or
-- (if ffmpeg has not finished) the open one.
local function pendingSegments(s)
  local pending = {}
  for _, job in ipairs(s.queue) do
    pending[job.k] = true
  end
  if s.current then
    pending[s.current.k] = true
  end
  if not s.audioDone then
    local ok, speech = pcall(function()
      return s.seg:hasSpeech()
    end)
    if ok and speech then
      pending[#s.segs] = true
    end
  end
  return pending
end

-- Every final text, plus the preview text of any segment still out. Only for
-- a Hammerspoon reload, which cannot wait. Never raises.
local function currentText(s)
  local ok, text, missing = pcall(function()
    return core.finishText(s.segs, pendingSegments(s))
  end)
  if ok then
    return text, missing
  end
  log("could not build the transcript: %s", tostring(text))
  local ok2, finals = pcall(core.joinFinals, s.segs)
  return ok2 and finals or "", false
end

-- ---------------------------------------------------------------------------
-- Late insert: watch for the paste of the pending text, remember where it
-- landed, and put the rest in there once it is transcribed.

local function clock()
  return hs.timer.absoluteTime() / 1e9
end

local function ax(el, name)
  local ok, v = pcall(el.attributeValue, el, name)
  if ok then
    return v
  end
  return nil
end

local function axSettable(el, name)
  local ok, v = pcall(el.isAttributeSettable, el, name)
  return ok and v == true
end

local function axSet(el, name, value)
  local ok, r = pcall(el.setAttributeValue, el, name, value)
  return ok and r ~= nil
end

local function axPid(el)
  local ok, pid = pcall(el.pid, el)
  return ok and pid or nil
end

local function axValid(el)
  local ok, valid = pcall(el.isValid, el)
  return ok and valid == true
end

-- Two accessibility elements are the same element (CFEqual).
local function sameElement(a, b)
  local ok, same = pcall(function()
    return a == b
  end)
  return ok and same == true
end

local function focusedElement()
  local ok, sys = pcall(hs.axuielement.systemWideElement)
  if not ok or not sys then
    return nil
  end
  return ax(sys, "AXFocusedUIElement")
end

-- The id of the window an element is in, or nil.
local function elementWindowId(el)
  local win = ax(el, "AXWindow")
  if not win then
    return nil
  end
  local ok, hsWin = pcall(win.asHSWindow, win)
  if not ok or not hsWin then
    return nil
  end
  return hsWin:id()
end

-- The text in `range` of `el`, or nil when the app does not say.
local function readRange(el, range)
  if not range then
    return nil
  end
  local ok, text = pcall(el.parameterizedAttributeValue, el, "AXStringForRange", range)
  if ok and type(text) == "string" then
    return text
  end
  local value = ax(el, "AXValue")
  if type(value) == "string" then
    return core.utf16Sub(value, range.loc, range.len)
  end
  return nil
end

-- A password field, or secure input on anywhere: never type there. If the
-- check itself is not available, treat it as secure.
local function isSecure(el)
  local ok, on = pcall(hs.eventtap.isSecureInputEnabled)
  if not ok or on ~= false then
    return true
  end
  return ax(el, "AXRole") == "AXSecureTextField" or ax(el, "AXSubrole") == "AXSecureTextField"
end

-- Our pending text is still what the clipboard holds.
local function clipIsOurs(s)
  local ok, count = pcall(hs.pasteboard.changeCount)
  return ok and s.clip ~= nil and count == s.clip.count
end

local function pendingOwner()
  for s in pairs(finishing) do
    if not s.dead and not s.delivering and clipIsOurs(s) then
      return s
    end
  end
  return nil
end

-- Where the paste went, read PASTE_SETTLE_SECONDS after the Cmd+V. Only a
-- paste that can be read back as exactly our text, in the app that was
-- frontmost at the key press, gives a target with ok = true.
local function readTarget(pid, pasted)
  local t = { ok = false, pid = pid, pasted = pasted }
  if not pid then
    t.why = "no frontmost app"
    return t
  end
  local app = hs.application.applicationForPID(pid)
  t.bundle = app and app:bundleID()
  local win = hs.window.focusedWindow()
  local winApp = win and win:application()
  if not winApp or winApp:pid() ~= pid then
    t.why = "focus left the app after the paste"
    return t
  end
  t.winId = win:id()
  local el = focusedElement()
  if not el or axPid(el) ~= pid then
    t.why = "no focused text element"
    return t
  end
  if isSecure(el) then
    t.why = "secure text"
    return t
  end
  t.el = el
  t.elWin = elementWindowId(el)
  local range, why = core.pastedRange(ax(el, "AXSelectedTextRange"), pasted)
  if not range then
    t.why = why
    return t
  end
  local text = readRange(el, range)
  if text ~= pasted then
    t.why = text == nil and "cannot read the pasted text back" or "the paste did not land as copied"
    return t
  end
  t.range = range
  t.ok = true
  return t
end

-- Re-checks, when the full text is in, that the remembered spot is still the
-- same one: same app, the window still there, the same element in it.
local function checkTarget(t)
  if not t or not t.ok then
    return t
  end
  local function no(why)
    return { ok = false, why = why }
  end
  local app = hs.application.applicationForPID(t.pid)
  if not app or app:bundleID() ~= t.bundle then
    return no("the app is gone")
  end
  local win = hs.window.get(t.winId)
  local winApp = win and win:application()
  if not winApp or winApp:pid() ~= t.pid then
    return no("the window is gone")
  end
  if not axValid(t.el) or axPid(t.el) ~= t.pid then
    return no("the text element is gone")
  end
  if t.elWin and elementWindowId(t.el) ~= t.elWin then
    return no("the text element is in another window now")
  end
  if isSecure(t.el) then
    return no("secure text")
  end
  return t
end

-- The Cmd+V watcher. It never changes or swallows the key (it always returns
-- false); it only notes that our pending text was pasted, and where.
local function onPasteKey(event)
  if selfPasting then
    return false
  end
  guard("paste watch", function()
    if event:getKeyCode() ~= hs.keycodes.map.v then
      return
    end
    local flags = event:getFlags()
    if not flags.cmd or flags.alt or flags.ctrl then
      return
    end
    local s = pendingOwner()
    if not s then
      return
    end
    s.pastes = s.pastes + 1
    if s.pastes > 1 then
      log("the pending text was pasted again: it will not be put in place")
      return
    end
    local app = hs.application.frontmostApplication()
    local pid = app and app:pid()
    s.pasteReading = true
    after(s, PASTE_SETTLE_SECONDS, function()
      local t = readTarget(pid, s.clip.text)
      s.target = t
      log("paste seen: %s", t.ok and "target remembered" or ("not usable: " .. tostring(t.why)))
      local function done()
        s.pasteReading = false
        maybeFinish(s)
      end
      if not t.ok or not cfg.aerospace then
        done()
        return
      end
      -- AeroSpace's id for the focused window, to focus it later. It is the
      -- macOS window id; if the two ever disagree, the target is not used.
      local args = { "list-windows", "--focused", "--format", "%{window-id}" }
      local task = spawn(s, cfg.aerospace, args, function(code, out)
        local id = code == 0 and tonumber((out or ""):match("%d+")) or nil
        if id and id ~= t.winId then
          log("AeroSpace window %d is not window %s", id, tostring(t.winId))
          t.ok, t.why = false, "AeroSpace and macOS disagree on the window"
        end
        t.aerospaceId = id
        done()
      end)
      if not task then
        done()
      end
    end)
  end)
  return false
end

local function startPasteWatch()
  if not cfg.lateInsert then
    return
  end
  if not pasteTap then
    pasteTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, onPasteKey)
  end
  if not pasteTap:isEnabled() then
    pasteTap:start()
  end
end

-- Off as soon as no transcript is pending, so no key is watched for nothing.
stopPasteWatch = function()
  if not pasteTap then
    return
  end
  for s in pairs(finishing) do
    if not s.dead and not s.delivering and s.clip then
      return
    end
  end
  pasteTap:stop()
end

-- Focuses window `id` (through AeroSpace when there is one, so a window on
-- another workspace works), and calls done(true) once macOS reports it as
-- the focused window, or done(false) after FOCUS_WAIT_SECONDS.
local function focusWindow(s, id, done)
  local started = now()
  local function wait()
    local win = hs.window.focusedWindow()
    if win and win:id() == id then
      done(true)
    elseif now() - started > FOCUS_WAIT_SECONDS then
      done(false)
    else
      after(s, 0.05, wait)
    end
  end
  if cfg.aerospace then
    local task = spawn(s, cfg.aerospace, { "focus", "--window-id", tostring(id) }, function(code, _, err)
      if code ~= 0 then
        log("aerospace focus --window-id %d failed: %s", id, err)
        done(false)
        return
      end
      wait()
    end)
    if task then
      return
    end
  end
  local win = hs.window.get(id)
  if win then
    win:focus()
  end
  wait()
end

-- The fallback for apps whose text cannot be set through accessibility:
-- focus the remembered window, check that the remembered element has focus,
-- select the pasted text (or check the caret is right behind it), paste, and
-- focus the previous window again. Nothing is pasted unless every check
-- passes. done(placed, how or why, seconds the switch took).
local function insertByKeys(s, t, full, rest, done)
  local prev = hs.window.focusedWindow()
  local prevId = prev and prev:id()
  local started = clock()
  local savedClip = not clipIsOurs(s) and hs.pasteboard.readAllData() or nil
  local function back(placed, why)
    local function report()
      -- The clipboard ends with the full text, unless it held something
      -- newer than our pending text: then that comes back.
      if savedClip then
        hs.pasteboard.writeAllData(savedClip)
      else
        hs.pasteboard.setContents(full)
      end
      local took = clock() - started
      log("focus switch for the late insert took %.3f s", took)
      done(placed, why, took)
    end
    if prevId and prevId ~= t.winId then
      focusWindow(s, prevId, function(ok)
        if not ok then
          log("could not focus the previous window %d again", prevId)
        end
        report()
      end)
    else
      report()
    end
  end
  focusWindow(s, t.aerospaceId or t.winId, function(focused)
    if not focused then
      back(false, "could not focus the window")
      return
    end
    local el = focusedElement()
    if not el or not sameElement(el, t.el) then
      back(false, "another element has focus")
      return
    end
    if isSecure(el) then
      back(false, "secure text")
      return
    end
    local plan, why = core.keysPlan({
      rangeSettable = axSettable(el, "AXSelectedTextRange"),
      caret = ax(el, "AXSelectedTextRange"),
      range = t.range,
    })
    if not plan then
      back(false, why)
      return
    end
    if plan == "select" then
      axSet(el, "AXSelectedTextRange", t.range)
      if not core.sameRange(ax(el, "AXSelectedTextRange"), t.range) or readRange(el, t.range) ~= t.pasted then
        back(false, "could not select the pasted text")
        return
      end
    end
    hs.pasteboard.setContents(plan == "select" and full or rest)
    selfPasting = s
    hs.eventtap.keyStroke({ "cmd" }, "v", 0)
    after(s, PASTE_LAND_SECONDS, function()
      selfPasting = false
      back(true, plan == "select" and "pasted over the partial text" or "pasted the rest")
    end)
  end)
end

-- Puts the rest in at the remembered spot: through accessibility first,
-- without moving focus; else by keystrokes. done(placed, how or why, seconds).
local function insertLate(s, t, full, done)
  local rest = core.remainder(full, t.pasted)
  local el = t.el
  local plan, why = core.insertPlan({
    secure = isSecure(el),
    rangeText = readRange(el, t.range),
    pasted = t.pasted,
    settable = axSettable(el, "AXSelectedTextRange") and axSettable(el, "AXSelectedText"),
  })
  if not plan then
    done(false, why)
    return
  end
  if plan == "ax" then
    local started = clock()
    if axSet(el, "AXSelectedTextRange", t.range) and axSet(el, "AXSelectedText", full) then
      local n = core.utf16Len(full)
      if readRange(el, { loc = t.range.loc, len = n }) == full then
        axSet(el, "AXSelectedTextRange", { loc = t.range.loc + n, len = 0 })
        done(true, "accessibility", clock() - started)
        return
      end
    end
    -- It did not take. Typing is only safe if the pasted text is untouched.
    if readRange(el, t.range) ~= t.pasted then
      done(false, "the text changed while it was being put in")
      return
    end
    log("accessibility did not take the text; trying keystrokes")
  end
  insertByKeys(s, t, full, rest, done)
end

-- ---------------------------------------------------------------------------
-- Finishing

-- What happens to the full transcript in "clipboard" mode.
local function deliverClipboard(s, text, done)
  if s.lost > 0 or s.serverGone then
    local dir = s.keptDir
    if dir then
      writeFile(dir .. "/transcript.txt", text .. "\n")
    end
    if text ~= "" then
      hs.pasteboard.setContents(text)
    end
    local home = os.getenv("HOME") or ""
    local shown = dir and home ~= "" and dir:sub(1, #home) == home and "~" .. dir:sub(#home + 1) or dir
    hs.alert.show(core.lostMessage(text, s.lost, s.goneWhy, shown), 8)
    done()
    return
  end
  if not s.clip then
    copyText(text)
    done()
    return
  end
  local target = checkTarget(s.target)
  local action, msg = core.lateAction({
    enabled = cfg.lateInsert,
    pastes = s.pastes,
    target = target,
    full = text,
    pasted = s.clip.text,
  })
  if target and not target.ok then
    log("late insert not possible: %s", tostring(target.why))
  end
  if action == "insert" then
    insertLate(s, target, text, function(placed, how, took)
      if placed then
        log("late insert done (%s)", how)
        if clipIsOurs(s) then
          hs.pasteboard.setContents(text)
        end
        hs.alert.show(core.placedMessage(text, took), 2)
      else
        log("late insert not done: %s", tostring(how))
        hs.pasteboard.setContents(text)
        hs.alert.show(core.COULD_NOT_PLACE, 3)
      end
      done()
    end)
    return
  end
  if text == "" then
    hs.alert.show("Nothing heard")
  elseif action == "done" or (text == s.clip.text and clipIsOurs(s)) then
    -- The clipboard already holds the whole transcript.
    if s.clip.pending then
      hs.alert.show(core.copiedMessage(text), 2)
    end
  else
    hs.pasteboard.setContents(text)
    hs.alert.show(msg or core.copiedMessage(text), 2)
  end
  done()
end

-- Delivers the full transcript, once, and ends the session. It is reached
-- when every segment is in, or given up after a real failure. Whatever fails
-- inside, the text still goes on the clipboard and the session is cleaned up.
local function finish(s)
  if s.dead or s.delivering then
    return
  end
  s.delivering = true
  guard("paste watch", stopPasteWatch)
  local ok, text = pcall(core.joinFinals, s.segs)
  if not ok then
    log("could not build the transcript: %s", tostring(text))
    text = ""
  end
  local finished = false
  local function done()
    if not finished then
      finished = true
      cleanup(s)
    end
  end
  local delivered = guard("deliver", function()
    if cfg.output == "paste" and s.lost == 0 and not s.serverGone then
      if text == "" then
        hs.alert.show("Nothing heard")
      else
        pasteInto(s, text)
      end
      done()
    else
      deliverClipboard(s, text, done)
    end
  end)
  if not delivered then
    guard("fallback copy", function()
      if text ~= "" then
        hs.pasteboard.setContents(text)
      end
    end)
    done()
  end
end

maybeFinish = function(s)
  if
    s.state == "finishing"
    and s.audioDone
    and #s.queue == 0
    and not s.finalBusy
    and not s.waiting
    and not s.pasteReading
  then
    finish(s)
  end
end

-- At stop: the final text so far goes on the clipboard at once, marked
-- pending while words are still out, and the paste watch starts.
local function copyPending(s)
  local text = core.joinFinals(s.segs)
  local pending = next(pendingSegments(s)) ~= nil
  if text == "" and not pending then
    return -- nothing heard so far and nothing coming: finish says so
  end
  local data = { ["public.utf8-plain-text"] = text }
  if pending then
    data[PENDING_TYPE] = "1"
  end
  if not hs.pasteboard.writeAllData(data) then
    hs.pasteboard.setContents(text)
  end
  s.clip = { text = text, count = hs.pasteboard.changeCount(), pending = pending }
  hs.alert.show(pending and core.pendingMessage(text) or core.copiedMessage(text), 2)
  startPasteWatch()
end

-- Stops recording: the stop sound plays and the overlay goes at once, ffmpeg
-- is interrupted so it writes its last chunk, and what is final so far is
-- copied. The session then finishes in the background, with no deadline,
-- while a new one can already start. Also used by the 24 h stop, the disk
-- guard and a lost mic, with a reason.
local function stop(s, reason)
  if s.state ~= "recording" then
    return
  end
  s.state = "finishing"
  s.stoppedAt = now()
  if session == s then
    session = nil
  end
  finishing[s] = true
  guard("stop sound", play, "stop")
  for _, t in ipairs({ s.pollTimer, s.interimTimer, s.diskTimer, s.maxTimer, s.elapsedTimer }) do
    guard("cancel timer", cancel, s, t)
  end
  if s.overlay then
    local overlay = s.overlay
    s.overlay = nil
    guard("delete overlay", function()
      overlay:delete()
    end)
  end
  if reason then
    guard("alert", hs.alert.show, reason, 4)
  end
  if s.ffmpeg then
    guard("interrupt ffmpeg", function()
      if s.ffmpeg:isRunning() then
        s.ffmpeg:interrupt() -- lets ffmpeg write its last chunk
        after(s, KILL_AFTER_SECONDS, function()
          if s.ffmpeg and s.ffmpeg:isRunning() then
            log("ffmpeg ignored SIGINT, killing it")
            killTask(s.ffmpeg)
          end
        end)
      end
    end)
  end
  if cfg.output ~= "paste" then
    guard("copy pending text", copyPending, s)
  end
end

-- whisper-server is gone for good: stop recording if we still are, keep the
-- audio of every segment not transcribed yet, and finish with what is there.
abort = function(s, why)
  if s.dead then
    return
  end
  log("giving up on whisper: %s", why)
  if s.state == "starting" then
    hs.alert.show("Dictation: " .. why, 4)
    cleanup(s)
    return
  end
  s.serverGone = true
  s.goneWhy = s.goneWhy or why
  stop(s)
  pumpFinal(s)
  maybeFinish(s)
end

local function onFfmpegExit(s, code, err)
  s.ffmpeg = nil
  if s.state == "recording" then
    log("ffmpeg exited %d: %s", code, err:sub(-400))
    stop(s, "Dictation: the microphone stopped")
  end
  guard("read last audio", function()
    readChunks(s, true)
    local last = s.seg:finish()
    if last then
      closeSegment(s, last)
    end
  end)
  s.audioDone = true
  maybeFinish(s)
end

local function checkDisk(s, onOk)
  local task = spawn(s, "/bin/df", { "-Pk", s.dir }, function(_, out)
    local free = core.parseDfFreeBytes(out)
    if not free then
      log("could not read free disk space: %s", out)
      if onOk then
        onOk()
      end
    elseif free < MIN_FREE_BYTES then
      log("only %.1f GB free", free / 1024 ^ 3)
      if s.state == "recording" then
        stop(s, "Dictation stopped: under 2 GB free disk")
      elseif s.state ~= "finishing" then
        -- While finishing, do nothing: cleanup here would discard the text.
        hs.alert.show("Dictation: under 2 GB free disk", 4)
        cleanup(s)
      end
    elseif onOk then
      onOk()
    end
  end)
  if not task and onOk then
    onOk()
  end
end

-- The input device for ffmpeg's avfoundation: the first configured mic that
-- is plugged in, else the system default input. AVFoundation splits its
-- input string on ":", so names containing one are skipped.
local function inputDevice()
  for _, name in ipairs(cfg.microphones) do
    if name:find(":", 1, true) then
      log("skipping microphone %q: names with ':' are not supported", name)
    elseif hs.audiodevice.findInputByName(name) then
      return name
    end
  end
  return "default"
end

local function begin(s)
  s.state = "recording"
  s.startedAt = now()
  s.lastAudioAt = s.startedAt
  local device = inputDevice()
  log("recording from %s", device)

  s.ffmpeg = spawn(s, cfg.ffmpeg, {
    "-hide_banner", "-nostdin", "-loglevel", "error",
    -- An input option, so it bounds the whole run even if Hammerspoon dies.
    "-t", tostring(MAX_SECONDS + 30),
    "-f", "avfoundation", "-i", ":" .. device,
    "-ac", "1", "-ar", tostring(core.SAMPLE_RATE), "-c:a", "pcm_s16le",
    "-f", "segment", "-segment_time", tostring(CHUNK_SECONDS), "-segment_format", "s16le",
    s.dir .. "/chunk-%08d.pcm",
  }, function(code, _, err)
    onFfmpegExit(s, code, err)
  end)
  if not s.ffmpeg then
    hs.alert.show("Dictation: could not start ffmpeg")
    cleanup(s)
    return
  end
  -- So a later Hammerspoon run can find and stop this ffmpeg (see sweep).
  local pid = s.ffmpeg:pid()
  if pid then
    writeFile(s.dir .. "/" .. PIDFILE, tostring(pid) .. "\n")
  end

  startServer(s)
  if s.dead then
    return
  end
  guard("overlay", function()
    s.overlay = newOverlay()
  end)
  play("start")

  s.pollTimer = every(s, POLL_SECONDS, function()
    readChunks(s, false)
    local quiet = now() - s.lastAudioAt
    local limit = s.nextChunk == 0 and FIRST_AUDIO_SECONDS or STALL_SECONDS
    if s.state == "recording" and quiet > limit then
      log("no audio for %d s", math.floor(quiet))
      stop(s, "Dictation: the microphone stopped sending audio")
    end
  end)
  if cfg.interimSeconds > 0 then
    s.interimTimer = every(s, cfg.interimSeconds, function()
      interim(s)
    end)
  end
  s.elapsedTimer = every(s, 1, function()
    render(s)
  end)
  s.diskTimer = every(s, 60, function()
    checkDisk(s)
  end)
  s.maxTimer = after(s, MAX_SECONDS, function()
    stop(s, "Dictation: 24 h limit reached")
  end)
  render(s)
end

local function start()
  local root = tmpRoot()
  if not root then
    hs.alert.show("Dictation: no temporary directory")
    return
  end
  -- Seed explicitly: the port, the inference path and the session name all
  -- come from math.random and must not be guessable.
  math.randomseed(os.time(), hs.timer.absoluteTime())
  local token = string.format("%08x%08x", math.random(0, 0x7fffffff), math.random(0, 0x7fffffff))
  local name = string.format("%s%d-%s", DIR_PREFIX, os.time(), token)
  local s = {
    state = "starting",
    name = name,
    dir = root .. name,
    tasks = {},
    timers = {},
    server = { attempts = 0, ready = false },
    seg = core.newSegmenter(cfg.segment),
    segs = { {} }, -- per segment: {final=, interim=}; the last one is open
    queue = {}, -- closed segments waiting for their final text, in order
    nextChunk = 0,
    interimCount = 0,
    lost = 0, -- segments not transcribed (their audio kept when possible)
    pastes = 0, -- Cmd+V of our pending text seen
    app = hs.application.frontmostApplication(),
    window = hs.window.focusedWindow(),
  }
  session = s
  -- mkdir -m 700, and fail rather than record into a directory we can't own.
  local task = spawn(s, "/bin/mkdir", { "-m", "700", s.dir }, function(code, _, err)
    if code ~= 0 then
      log("mkdir %s failed: %s", s.dir, err)
      hs.alert.show("Dictation: cannot create its temp directory")
      cleanup(s)
      return
    end
    checkDisk(s, function()
      begin(s)
    end)
  end)
  if not task then
    hs.alert.show("Dictation: cannot create its temp directory")
    cleanup(s)
  end
end

function M.toggle()
  if not ready then
    hs.alert.show("Dictation: starting up…")
    return
  end
  local s = session
  if s and s.dead then
    session = nil -- a dead session must never block the next one
    s = nil
  end
  if not s then
    start() -- earlier sessions may still be finishing: they carry on
  elseif s.state == "recording" then
    stop(s)
  else
    hs.alert.show("Dictation: starting…")
  end
end

-- Stops the ffmpeg a dead session left behind, found by the pid in its
-- dir. The pid is only used if that process is still an ffmpeg with this
-- session dir in its arguments, so a recycled pid is left alone.
local function killStale(dir)
  local f = io.open(dir .. "/" .. PIDFILE, "r")
  if not f then
    return
  end
  local pid = tonumber(f:read("*l") or "")
  f:close()
  if not pid or pid < 2 or pid ~= math.floor(pid) then
    return
  end
  local cmd = hs.execute(string.format("/bin/ps -p %d -o command=", pid)) or ""
  if cmd:find("ffmpeg", 1, true) and cmd:find(dir, 1, true) then
    log("stopping stale ffmpeg %d", pid)
    hs.execute(string.format("/bin/kill -KILL %d", pid))
  end
end

-- After a crash or force quit, earlier sessions may have left ffmpeg or
-- whisper-server running and audio in temp dirs. Every child process has its
-- session name in its arguments, so pkill finds them; then the dirs go.
local function sweep(done)
  local root = tmpRoot()
  local function removeDirs()
    if root then
      local ok, iter, state = pcall(hs.fs.dir, root)
      if ok and iter then
        for file in iter, state do
          if file:sub(1, #DIR_PREFIX) == DIR_PREFIX then
            log("removing leftover %s", file)
            killStale(root .. file)
            removeTree(root .. file)
          end
        end
      end
    end
    sweepTask = nil
    done()
  end
  sweepTask = hs.task.new("/usr/bin/pkill", removeDirs, { "-f", SWEEP_PATTERN })
  if not sweepTask or not sweepTask:start() then
    removeDirs()
  end
end

local function startTrackpadTap()
  local detector = core.newTapDetector({ fingers = 4, maxSeconds = 0.25, maxMove = 0.03 })
  local types = hs.eventtap.event.types
  tapWatcher = hs.eventtap.new({ types.gesture }, function(event)
    local touches = {}
    for _, t in ipairs(event:getTouches() or {}) do
      local pos = t.normalizedPosition or {}
      local phase = t.phase
      table.insert(touches, {
        id = t.identity,
        x = pos.x or 0,
        y = pos.y or 0,
        down = t.touching ~= false and phase ~= "ended" and phase ~= "cancelled",
      })
    end
    if detector:feed(now(), touches) then
      -- Out of the event callback, so a slow start never stalls the tap.
      toggleTimer = hs.timer.doAfter(0, M.toggle)
    end
    return false
  end)
  tapWatcher:start()
  -- macOS disables an event tap that it thinks is too slow; turn it back on.
  M.tapWatchdog = hs.timer.doEvery(30, function()
    if tapWatcher and not tapWatcher:isEnabled() then
      tapWatcher:start()
    end
  end)
end

function M.start(config)
  cfg = config
  cfg.microphones = cfg.microphones or {}
  cfg.interimSeconds = cfg.interimSeconds or 1.5
  cfg.output = cfg.output == "paste" and "paste" or "clipboard"
  cfg.lateInsert = cfg.lateInsert ~= false
  if cfg.aerospace and not hs.fs.attributes(cfg.aerospace) then
    log("no AeroSpace at %s: windows are focused through macOS", cfg.aerospace)
    cfg.aerospace = nil
  end
  sounds.start = hs.sound.getByName("Tink")
  sounds.stop = hs.sound.getByName("Pop")

  M.hotkey = hs.hotkey.bind(cfg.mods, cfg.key, M.toggle)
  if cfg.trackpadTap then
    startTrackpadTap()
  end
  sweep(function()
    ready = true
  end)

  -- Hammerspoon reload or quit: leave nothing running or on disk.
  local previous = hs.shutdownCallback
  hs.shutdownCallback = function()
    -- A reload cannot wait for whisper. Sessions still finishing keep the
    -- audio of their unfinished segments (see keepAudio). The newest session
    -- copies its finished segments, plus the open one's preview text.
    local all, newest = {}, nil
    for s in pairs(finishing) do
      table.insert(all, s)
      if not newest or (s.stoppedAt or 0) > (newest.stoppedAt or 0) then
        newest = s
      end
    end
    if session then
      table.insert(all, session)
      newest = session
    end
    for _, s in ipairs(all) do
      guard("shutdown keep", function()
        for _, job in ipairs(s.queue) do
          keepAudio(s, job)
        end
        s.queue = {}
      end)
    end
    if newest then
      guard("shutdown copy", function()
        if cfg.output ~= "paste" then
          local text, missing = currentText(newest)
          if text ~= "" then
            copyText(text, missing)
          end
        end
      end)
    end
    for _, s in ipairs(all) do
      cleanup(s)
    end
    if previous then
      previous()
    end
  end
  return M
end

return M
