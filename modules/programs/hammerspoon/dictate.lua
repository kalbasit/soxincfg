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
--   * At stop, the last segment gets FINISH_DEADLINE_SECONDS (4 s) to come
--     back from whisper; then, or as soon as it is back, the whole text is
--     copied to the clipboard once (or pasted, in "paste" mode). If the
--     deadline cut a segment off, its latest preview text is used instead.
--     There is never a second press to wait for. In "clipboard" mode nothing
--     is typed or pasted and focus is never touched while you talk.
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
local FINISH_DEADLINE_SECONDS = 4 -- from stop: then copy what we have, whatever is still running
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
local session -- the running session, or nil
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
    status = "Copying…"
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
  s.server.ready = false
  local started = now()
  local function poll()
    if s.dead then
      return
    end
    if now() - started > SERVER_READY_SECONDS then
      log("whisper-server at %s not ready after %d s", cfg.serverUrl, SERVER_READY_SECONDS)
      hs.alert.show("Dictation: the whisper-server service is not running (see console)", 4)
      abort(s)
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
      hs.alert.show("Dictation: whisper-server keeps failing (see console)", 4)
      abort(s)
    end
  end, function() end)
  if not task then
    hs.alert.show("Dictation: could not start whisper-server", 4)
    abort(s)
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

-- Closed segments are transcribed one at a time, in order, so each can be
-- given the text before it as a prompt.
pumpFinal = function(s)
  if s.finalBusy or #s.queue == 0 or not s.server.ready then
    return
  end
  local job = table.remove(s.queue, 1)
  s.finalBusy = true
  s.current = job
  transcribe(s, job.wav, core.prompt(s.segs, PROMPT_CHARS), job.speech, function(text, failed)
    s.finalBusy = false
    s.current = nil
    os.remove(job.wav)
    local seg = s.segs[job.k]
    if failed then
      s.failed = s.failed + 1
      seg.final = seg.interim or ""
    else
      seg.final = text or ""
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
    log("could not write %s", wav)
    s.failed = s.failed + 1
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

-- Ends the session for good. Every step is guarded, so the overlay is gone
-- and `session` is nil afterwards even if killing a task or stopping a timer
-- throws.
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

-- What to deliver now: every final text, and the preview text of any segment
-- that is still out. Never raises.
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

-- Delivers the text, once, and ends the session. It is reached when the last
-- segment is back, at the deadline, or on a hotkey or tap while finishing.
-- Whatever fails inside, the text is still delivered (as far as it can be) and
-- the session is cleaned up.
local function finish(s)
  if s.dead or s.delivering then
    return
  end
  s.delivering = true
  local text, missing = currentText(s)
  local failed = s.failed
  guard("deliver", function()
    if text == "" then
      if failed > 0 then
        hs.alert.show("Dictation: whisper failed (see console)")
      else
        hs.alert.show("Nothing heard")
      end
      return
    end
    if cfg.output == "paste" then
      pasteInto(s, text)
    else
      copyText(text, missing)
    end
    if failed > 0 then
      hs.alert.show(string.format("Dictation: %d segment(s) failed (see console)", failed), 3)
    end
  end)
  guard("stop sound", function()
    play("stop")
  end)
  cleanup(s)
end

maybeFinish = function(s)
  if s.state == "finishing" and s.audioDone and #s.queue == 0 and not s.finalBusy then
    finish(s)
  end
end

-- Stops recording. ffmpeg is interrupted so it writes its last chunk, and the
-- last segment gets FINISH_DEADLINE_SECONDS to be transcribed. The deadline is
-- a plain timer armed first, so it does not depend on ffmpeg, curl or anything
-- else calling back. Also used by the 24 h stop, the disk guard and a lost mic,
-- with a reason.
local function stop(s, reason)
  if s.state ~= "recording" then
    return
  end
  s.state = "finishing"
  s.stoppedAt = now()
  s.deadlineTimer = after(s, FINISH_DEADLINE_SECONDS, function()
    log("finish deadline reached")
    finish(s)
  end)
  for _, t in ipairs({ s.pollTimer, s.interimTimer, s.diskTimer, s.maxTimer, s.elapsedTimer }) do
    guard("cancel timer", cancel, s, t)
  end
  if reason then
    guard("alert", hs.alert.show, reason, 4)
  end
  render(s)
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
end

-- Gives up waiting: delivers what we have now.
abort = function(s)
  if s.dead then
    return
  end
  if s.state == "starting" then
    cleanup(s)
    return
  end
  finish(s)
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
    failed = 0,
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
    start()
  elseif s.state == "recording" then
    stop(s)
  elseif s.state == "finishing" then
    abort(s) -- a press while finishing: copy at once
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
    if session then
      -- A reload while recording or finishing copies the finished segments, and
      -- the open one's preview text when there is one.
      guard("shutdown copy", function()
        if cfg.output ~= "paste" then
          local text, missing = currentText(session)
          if text ~= "" then
            copyText(text, missing)
          end
        end
      end)
      cleanup(session)
    end
    if previous then
      previous()
    end
  end
  return M
end

return M
