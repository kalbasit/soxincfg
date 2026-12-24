-- The parts of dictate.lua that need no Hammerspoon: cutting the audio into
-- segments at pauses, WAV files, the overlay's text, the trackpad tap and a
-- few parsers. Plain Lua 5.4, unit-tested by dictate-core-test.lua.
local M = {}

M.SAMPLE_RATE = 16000 -- whisper's rate; ffmpeg delivers mono s16le at this rate

-- Segment tuning. Every field can be overridden through newSegmenter's opts.
M.SEGMENT_DEFAULTS = {
  frameMs = 20, -- loudness is measured per frame of this length
  minSeconds = 2.5, -- a pause only closes a segment at least this long
  maxSeconds = 22, -- a segment is cut anyway at this length ...
  hardCutWindowSeconds = 3, -- ... at its quietest frame in this last stretch
  pauseSeconds = 0.45, -- this much silence is a pause
  thresholdDb = -40, -- frames quieter than this (dBFS) are silent ...
  noiseMarginDb = 8, -- ... or quieter than the noise floor plus this
  floorRiseDbPerSecond = 1, -- how fast the noise floor estimate creeps up
  padSeconds = 0.3, -- silence kept ahead of speech when a segment starts
  minSpeechSeconds = 0.25, -- a segment with less sound than this is dropped
}

-- RMS level in dBFS of `n` 16-bit samples whose squares sum to `sumSquares`.
function M.rmsDb(sumSquares, n)
  if n == 0 or sumSquares <= 0 then
    return -120
  end
  local rms = math.sqrt(sumSquares / n) / 32768
  return math.max(20 * math.log(rms, 10), -120)
end

local Segmenter = {}
Segmenter.__index = Segmenter

-- Cuts a stream of mono s16le PCM into segments. push() takes bytes as they
-- arrive and returns the segments it closed; a segment closes in the middle
-- of the first pause once it is minSeconds long, or at its quietest moment
-- near maxSeconds. Silence ahead of speech is dropped as it comes (padSeconds
-- of it are kept), so a long pause neither grows memory nor makes segments,
-- and a second cut needs speech to have resumed first.
function M.newSegmenter(opts)
  local o = {}
  for k, v in pairs(M.SEGMENT_DEFAULTS) do
    o[k] = v
  end
  for k, v in pairs(opts or {}) do
    o[k] = v
  end
  local rate = o.sampleRate or M.SAMPLE_RATE
  local samples = math.floor(rate * o.frameMs / 1000)
  local function frames(seconds)
    return math.max(1, math.floor(seconds * 1000 / o.frameMs + 0.5))
  end
  return setmetatable({
    o = o,
    frameSamples = samples,
    frameBytes = samples * 2,
    fmt = "<" .. string.rep("i2", samples),
    minFrames = frames(o.minSeconds),
    maxFrames = frames(o.maxSeconds),
    windowFrames = frames(o.hardCutWindowSeconds),
    pauseFrames = frames(o.pauseSeconds),
    padFrames = frames(o.padSeconds),
    minSpeechFrames = frames(o.minSpeechSeconds),
    rise = o.floorRiseDbPerSecond * o.frameMs / 1000,
    buf = "", -- PCM of the open segment, starting on a frame boundary
    db = {}, -- level per analysed frame of the open segment
    sp = {}, -- true for frames that are not silent
    speech = 0, -- number of non-silent frames in the open segment
    silentRun = 0, -- silent frames at the end of the open segment
    floor = nil, -- noise floor estimate (dBFS)
  }, Segmenter)
end

function Segmenter:frameLevel(pos)
  local vals = table.pack(string.unpack(self.fmt, self.buf, pos))
  local sum = 0
  for i = 1, self.frameSamples do
    local v = vals[i]
    sum = sum + v * v
  end
  return M.rmsDb(sum, self.frameSamples)
end

function Segmenter:isSilent(db)
  local o = self.o
  -- The floor starts at its lowest useful value, drops to any quieter
  -- frame and creeps up otherwise, so it settles on steady noise (a fan)
  -- within seconds while the dips between words keep pulling it down.
  local lowest = o.thresholdDb - o.noiseMarginDb
  if not self.floor or db < self.floor then
    self.floor = math.max(math.min(db, self.floor or lowest), lowest)
  else
    self.floor = self.floor + self.rise
  end
  return db < math.max(o.thresholdDb, self.floor + o.noiseMarginDb)
end

-- Removes the first `count` frames of the open segment; returns their PCM
-- and how many of them were not silent.
function Segmenter:take(count)
  local bytes = count * self.frameBytes
  local pcm = self.buf:sub(1, bytes)
  self.buf = self.buf:sub(bytes + 1)
  local taken = 0
  for i = 1, count do
    if self.sp[i] then
      taken = taken + 1
    end
  end
  local n = #self.db
  table.move(self.db, count + 1, n, 1)
  table.move(self.sp, count + 1, n, 1)
  for i = n - count + 1, n do
    self.db[i] = nil
    self.sp[i] = nil
  end
  self.speech = self.speech - taken
  self.silentRun = math.min(self.silentRun, #self.db)
  return pcm, taken
end

function Segmenter:close(count)
  local pcm, speech = self:take(count)
  return {
    pcm = pcm,
    seconds = #pcm / 2 / (self.o.sampleRate or M.SAMPLE_RATE),
    speechFrames = speech,
    keep = speech >= self.minSpeechFrames,
  }
end

-- Frame count to cut after for a forced cut: the quietest frame of the last
-- windowFrames (the latest one on a tie), never before minFrames.
function Segmenter:quietest()
  local n = #self.db
  local best, bestDb = n, math.huge
  for i = math.max(self.minFrames, n - self.windowFrames + 1), n do
    if self.db[i] <= bestDb then
      best, bestDb = i, self.db[i]
    end
  end
  return best
end

function Segmenter:push(bytes)
  self.buf = self.buf .. bytes
  local out = {}
  while (#self.db + 1) * self.frameBytes <= #self.buf do
    local i = #self.db + 1
    local db = self:frameLevel((i - 1) * self.frameBytes + 1)
    local silent = self:isSilent(db)
    self.db[i] = db
    self.sp[i] = not silent
    if silent then
      self.silentRun = self.silentRun + 1
    else
      self.silentRun = 0
      self.speech = self.speech + 1
    end

    if self.speech == 0 then
      if #self.db > self.padFrames then
        self:take(#self.db - self.padFrames)
      end
    elseif #self.db >= self.minFrames and self.silentRun >= self.pauseFrames then
      -- In the middle of the pause seen so far; the rest of the pause opens
      -- the next segment, which then sheds it as leading silence.
      table.insert(out, self:close(#self.db - math.floor(self.silentRun / 2)))
    elseif #self.db >= self.maxFrames then
      table.insert(out, self:close(self:quietest()))
    end
  end
  return out
end

-- The open segment's PCM (for interim transcripts) and its non-silent frames.
function Segmenter:open()
  return self.buf, self.speech
end

function Segmenter:hasSpeech()
  return self.speech >= self.minSpeechFrames
end

-- Closes whatever is open (including a trailing partial frame) at the end of
-- the recording. Returns the segment, or nil if nothing is open.
function Segmenter:finish()
  if #self.buf == 0 then
    return nil
  end
  local seg = self:close(#self.db)
  if #self.buf > 0 then
    seg.pcm = seg.pcm .. self.buf
    seg.seconds = #seg.pcm / 2 / (self.o.sampleRate or M.SAMPLE_RATE)
    self.buf = ""
  end
  return seg
end

-- A 16-bit mono WAV file holding `pcm`.
function M.wav(pcm, rate)
  rate = rate or M.SAMPLE_RATE
  if #pcm % 2 == 1 then
    pcm = pcm:sub(1, -2)
  end
  local n = #pcm
  return string.pack(
    "<c4I4c4c4I4I2I2I4I4I2I2c4I4",
    "RIFF", 36 + n, "WAVE",
    "fmt ", 16, 1, 1, rate, rate * 2, 2, 16,
    "data", n
  ) .. pcm
end

-- What whisper produces from silence; treated as "heard nothing". Compared
-- after lowercasing and stripping punctuation.
M.HALLUCINATIONS = {
  [""] = true,
  ["you"] = true,
  ["thank you"] = true,
  ["thank you very much"] = true,
  ["thanks"] = true,
  ["thanks for watching"] = true,
  ["thank you for watching"] = true,
  ["bye"] = true,
}

function M.cleanTranscript(text)
  return ((text or "")
    :gsub("%[[^%]]*%]", " ") -- [BLANK_AUDIO], [Music], ...
    :gsub("%([^%)]*%)", " ") -- (silence), (wind blowing), ...
    :gsub("%s+", " ")
    :gsub("^%s+", "")
    :gsub("%s+$", ""))
end

-- Speech frames (20 ms each) under which a segment counts as "little speech":
-- only then are the stock phrases above treated as hallucinations. A closing
-- "Thanks." that follows real speech is kept.
M.LITTLE_SPEECH_FRAMES = 50 -- 1 s

function M.isHallucination(text, speechFrames)
  local key = text:lower():gsub("%p", ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if key == "" then
    return true
  end
  if speechFrames and speechFrames >= M.LITTLE_SPEECH_FRAMES then
    return false
  end
  return M.HALLUCINATIONS[key] == true
end

-- A cleaned transcript, or nil if it is empty or a known hallucination.
-- `speechFrames` is the segment's speech frame count; without it the segment
-- is assumed to have little speech.
function M.transcript(text, speechFrames)
  local clean = M.cleanTranscript(text)
  if M.isHallucination(clean, speechFrames) then
    return nil
  end
  return clean
end

local function join(parts)
  local out = {}
  for _, p in ipairs(parts) do
    if p and p ~= "" then
      table.insert(out, p)
    end
  end
  return table.concat(out, " ")
end

-- The final text of segments in order ({final=...} per segment; segments
-- with no final yet are skipped).
function M.joinFinals(segs)
  local parts = {}
  for _, seg in ipairs(segs) do
    table.insert(parts, seg.final)
  end
  return join(parts)
end

-- The text to deliver when time is up. `pending` is a set of segment indexes
-- whose final text is not in yet: for those the latest interim (preview) text
-- stands in. `missing` is true when such a segment has nothing at all, not even
-- an interim, so its last few words are lost.
function M.finishText(segs, pending)
  local parts, missing = {}, false
  for k, seg in ipairs(segs) do
    local text = seg.final
    if text == nil and pending[k] then
      text = seg.interim
      if text == nil then
        missing = true
      end
    end
    table.insert(parts, text)
  end
  return join(parts), missing
end

-- Words in a transcript: runs of non-space characters.
function M.wordCount(text)
  local n = 0
  for _ in (text or ""):gmatch("%S+") do
    n = n + 1
  end
  return n
end

-- The notification shown once the transcript is on the clipboard.
function M.copiedMessage(text)
  local n = M.wordCount(text)
  return string.format("Transcript copied, %d word%s", n, n == 1 and "" or "s")
end

-- The last `maxChars` of text, cut at a word, with a leading ellipsis.
function M.tail(text, maxChars)
  if #text <= maxChars then
    return text
  end
  local cut = text:sub(-maxChars)
  local word = cut:find(" ", 1, true)
  if word and word < #cut then
    cut = cut:sub(word + 1)
  end
  -- Don't start in the middle of a UTF-8 sequence.
  cut = cut:gsub("^[\128-\191]+", "")
  return "…" .. cut
end

-- The overlay's text: finals are a prefix of the segments (they are
-- transcribed in order), the rest show their interim text. Returns the final
-- part and the interim part, together at most about maxChars long.
function M.displayText(segs, maxChars)
  local finals, interims = {}, {}
  local inFinals = true
  for _, seg in ipairs(segs) do
    if inFinals and seg.final then
      table.insert(finals, seg.final)
    else
      inFinals = false
      table.insert(interims, seg.final or seg.interim)
    end
  end
  local final, interim = join(finals), join(interims)
  local whole = join({ final, interim })
  if #whole <= maxChars then
    if final ~= "" and interim ~= "" then
      final = final .. " "
    end
    return final, interim
  end
  if #interim >= maxChars then
    return "", M.tail(interim, maxChars)
  end
  local finalPart = M.tail(final, maxChars - #interim - 1)
  return finalPart .. (interim ~= "" and " " or ""), interim
end

-- The end of the text so far, given to whisper as context for the next
-- segment (keeps casing and punctuation consistent across cuts).
function M.prompt(segs, maxChars)
  local text = M.joinFinals(segs)
  if #text <= maxChars then
    return text
  end
  return M.tail(text, maxChars):gsub("^…", "")
end

function M.formatElapsed(seconds)
  seconds = math.floor(seconds)
  return string.format("%d:%02d:%02d", seconds // 3600, seconds % 3600 // 60, seconds % 60)
end

-- Free bytes from `df -Pk <dir>` output (Available is the 4th column).
function M.parseDfFreeBytes(output)
  local avail
  for _, _, free in (output or ""):gmatch("%s(%d+)%s+(%d+)%s+(%d+)%s+%d+%%") do
    avail = tonumber(free)
  end
  return avail and avail * 1024 or nil
end

-- A four-finger tap: exactly four fingers touch down and all lift within
-- maxSeconds, none moving more than maxMove (in the trackpad's normalized
-- 0..1 coordinates). feed() takes the time and the touches of one event,
-- each {id=, x=, y=, down=bool}, and returns true when a tap completes.
local Tap = {}
Tap.__index = Tap

function M.newTapDetector(opts)
  opts = opts or {}
  local t = setmetatable({
    fingers = opts.fingers or 4,
    maxSeconds = opts.maxSeconds or 0.25,
    maxMove = opts.maxMove or 0.03,
  }, Tap)
  t:reset()
  return t
end

function Tap:reset()
  self.active = false
  self.startedAt = nil
  self.origin = {}
  self.seen = 0
  self.most = 0
  self.spoiled = false
end

function Tap:feed(now, touches)
  local down = 0
  for _, touch in ipairs(touches) do
    if touch.down then
      down = down + 1
      local o = self.origin[touch.id]
      if not o then
        self.origin[touch.id] = { x = touch.x, y = touch.y }
        self.seen = self.seen + 1
      elseif math.abs(touch.x - o.x) > self.maxMove or math.abs(touch.y - o.y) > self.maxMove then
        self.spoiled = true
      end
    end
  end
  if down > 0 and not self.active then
    self.active = true
    self.startedAt = now
  end
  if not self.active then
    return false
  end
  self.most = math.max(self.most, down)
  if now - self.startedAt > self.maxSeconds then
    self.spoiled = true
  end
  if down == 0 then
    local tapped = not self.spoiled and self.seen == self.fingers and self.most == self.fingers
    self:reset()
    return tapped
  end
  return false
end

return M
