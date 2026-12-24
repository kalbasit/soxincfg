-- Unit tests for dictate-core.lua (not installed). Run from this directory:
--   nix shell nixpkgs#lua5_4 -c lua dictate-core-test.lua
package.path = "./?.lua;" .. package.path
local core = require("dictate-core")

local failures = 0
local function check(cond, msg)
  if not cond then
    failures = failures + 1
    print("FAIL: " .. msg)
  end
end
local function eq(a, b, msg)
  check(a == b, string.format("%s: expected %s, got %s", msg, tostring(b), tostring(a)))
end
local function near(a, b, tol, msg)
  check(math.abs(a - b) <= tol, string.format("%s: expected %s ±%s, got %s", msg, b, tol, a))
end

local RATE = core.SAMPLE_RATE

-- PCM helpers: `seconds` of a 200 Hz tone at `amp` (0 = digital silence).
local function tone(seconds, amp)
  local n = math.floor(seconds * RATE + 0.5)
  local parts = {}
  for i = 0, n - 1 do
    parts[#parts + 1] = string.pack("<i2", math.floor(amp * math.sin(2 * math.pi * 200 * i / RATE)))
  end
  return table.concat(parts)
end
local LOUD = 6000 -- about -15 dBFS
local QUIET = 30 -- about -60 dBFS: background noise
local function speech(s)
  return tone(s, LOUD)
end
local function silence(s)
  return tone(s, QUIET)
end
local function seconds(pcm)
  return #pcm / 2 / RATE
end

-- Feeds pcm in 0.2 s chunks, like ffmpeg's segment files.
local function feed(seg, pcm, out)
  out = out or {}
  local chunk = math.floor(0.2 * RATE) * 2
  for i = 1, #pcm, chunk do
    for _, s in ipairs(seg:push(pcm:sub(i, i + chunk - 1))) do
      table.insert(out, s)
    end
  end
  return out
end

-- rmsDb
near(core.rmsDb(0, 10), -120, 0, "rmsDb silence")
near(core.rmsDb(32768 ^ 2 * 10, 10), 0, 1e-9, "rmsDb full scale")

-- A phrase, a pause, a phrase: one cut in the middle of the first pause, as
-- soon as the pause is long enough; the second phrase stays open.
do
  local seg = core.newSegmenter()
  local out = feed(seg, speech(3) .. silence(0.6) .. speech(2))
  eq(#out, 1, "one pause -> one segment")
  near(out[1].seconds, 3 + 0.45 / 2, 0.05, "cut in the middle of the pause")
  check(out[1].keep, "spoken segment is kept")
  local fin = seg:finish()
  check(fin and fin.keep, "open phrase closes at finish")
  -- The kept pad of silence plus the second phrase.
  near(fin.seconds, 0.3 + 2, 0.25, "second phrase with its leading pad")
end

-- No audio lost or duplicated: without a long pause, nothing is dropped, so
-- the segments add up exactly to the input.
do
  local seg = core.newSegmenter()
  local pcm = speech(3) .. silence(0.5) .. speech(4) .. silence(0.5) .. speech(1.13)
  local out = feed(seg, pcm)
  table.insert(out, seg:finish())
  local whole = {}
  for _, s in ipairs(out) do
    whole[#whole + 1] = s.pcm
  end
  eq(#out, 3, "two pauses -> three segments")
  eq(table.concat(whole), pcm, "segments rebuild the stream byte for byte")
end

-- A pause shorter than pauseSeconds does not cut; one in a segment shorter
-- than minSeconds does not either.
do
  local seg = core.newSegmenter()
  eq(#feed(seg, speech(3) .. silence(0.3) .. speech(1)), 0, "short pause: no cut")
  seg = core.newSegmenter()
  eq(#feed(seg, speech(1) .. silence(0.6) .. speech(1)), 0, "short segment: no cut")
end

-- Finding #6: a long pause makes one cut, not one every maxSeconds, and its
-- silence is not kept in memory.
do
  local seg = core.newSegmenter()
  local out = feed(seg, speech(3) .. silence(120))
  eq(#out, 1, "one cut for a two-minute pause")
  local pcm, sp = seg:open()
  eq(sp, 0, "nothing spoken in the open segment")
  check(seconds(pcm) <= 0.3 + 0.2 + 0.001, "leading silence is trimmed to the pad")
  out = feed(seg, speech(3) .. silence(0.6))
  eq(#out, 1, "speech after the pause cuts again")
end

-- Nobody pauses: cut at maxSeconds, at the quietest frame near the end.
do
  local seg = core.newSegmenter()
  -- 20.5 s of speech, a 0.2 s dip (not a pause), more speech.
  local out = feed(seg, speech(20.5) .. silence(0.2) .. speech(5))
  eq(#out, 1, "forced cut")
  near(out[1].seconds, 20.7, 0.05, "forced cut at the quietest point")
  seg = core.newSegmenter()
  out = feed(seg, speech(50))
  eq(#out, 2, "constant speech: a cut every maxSeconds")
  check(out[1].seconds > 19 - 0.01 and out[1].seconds <= 22 + 0.01, "forced cut within the last 3 s before maxSeconds")
end

-- Silence only, or a click: nothing kept.
do
  local seg = core.newSegmenter()
  eq(#feed(seg, silence(30)), 0, "silence: no segment")
  local fin = seg:finish()
  check(fin == nil or not fin.keep, "silence: finish keeps nothing")
  seg = core.newSegmenter()
  feed(seg, silence(1) .. speech(0.1) .. silence(1))
  check(not seg:hasSpeech(), "a click is not speech")
  eq(core.newSegmenter():finish(), nil, "finish with nothing open")
end

-- A steady noise floor above thresholdDb (a fan) still lets pauses through.
do
  local seg = core.newSegmenter()
  local noise = function(s)
    return tone(s, 400) -- about -38 dBFS
  end
  feed(seg, noise(15)) -- the floor settles on the noise
  local out = feed(seg, speech(3) .. noise(0.6) .. speech(1))
  eq(#out, 1, "pause found above a noisy floor")
end

-- Digital silence (no mic permission) never counts as speech.
do
  local seg = core.newSegmenter()
  eq(#feed(seg, tone(10, 0)), 0, "zeros: no segment")
  check(not seg:hasSpeech(), "zeros: no speech")
end

-- WAV header
do
  local w = core.wav(string.rep("\0", 3200))
  eq(#w, 44 + 3200, "wav size")
  eq(w:sub(1, 4), "RIFF", "wav RIFF")
  eq(w:sub(9, 16), "WAVEfmt ", "wav WAVE fmt")
  eq(string.unpack("<I4", w, 25), RATE, "wav rate")
  eq(string.unpack("<I4", w, 41), 3200, "wav data size")
  eq(#core.wav("abc"), 44 + 2, "odd byte dropped")
end

-- Transcripts
eq(core.transcript("  Hello [BLANK_AUDIO] world (wind) "), "Hello world", "cleaned transcript")
eq(core.transcript(" Thank you. "), nil, "hallucination dropped")
eq(core.transcript(" Thanks. ", 10), nil, "stock phrase dropped when little speech")
eq(core.transcript(" Thanks. ", 80), "Thanks.", "stock phrase kept when the segment has speech")
eq(core.transcript("[BLANK_AUDIO]", 200), nil, "blank dropped even with speech")
eq(core.transcript("[BLANK_AUDIO]"), nil, "blank dropped")

-- Joining and display
do
  local segs = { { final = "One." }, { final = "" }, { final = "Two." }, { interim = "three" }, { interim = "fo" } }
  eq(core.joinFinals(segs), "One. Two.", "finals joined in order")
  eq(core.joinFinals({ { final = "A" }, {}, { final = "" }, { final = "B" } }), "A B", "join skips empty and pending")
  eq(core.joinFinals({}), "", "join of nothing is empty")

  -- finishText: finals, plus the interim of a segment that is still out.
  local text, missing = core.finishText({ { final = "One." }, { interim = "tw" }, {} }, { [2] = true })
  eq(text, "One. tw", "finishText: interim stands in for a pending final")
  check(not missing, "finishText: interim present, nothing missing")
  text, missing = core.finishText({ { final = "One." }, {} }, { [2] = true })
  eq(text, "One.", "finishText: pending with nothing back")
  check(missing, "finishText: nothing back is flagged missing")
  text, missing = core.finishText({ { final = "A", interim = "stale" }, { final = "B" } }, { [1] = true })
  eq(text, "A B", "finishText: a final wins over its interim")
  check(not missing, "finishText: finals never missing")
  text, missing = core.finishText({ { interim = "ghost" }, {} }, {})
  eq(text, "", "finishText: an interim of a segment that is not pending is ignored")
  check(not missing, "finishText: the empty open entry is not missing")
  text, missing = core.finishText({ { interim = "" }, { final = "x" } }, { [1] = true })
  eq(text, "x", "finishText: an empty interim adds nothing")
  check(not missing, "finishText: an empty interim still came back")
  eq(core.finishText({}, {}), "", "finishText of nothing")
  eq(core.wordCount("One. Two."), 2, "word count")
  eq(core.wordCount("  spaced   out\nwords  "), 3, "word count ignores extra whitespace")
  eq(core.wordCount(""), 0, "word count of empty")
  eq(core.copiedMessage("Hello there."), "Transcript copied, 2 words", "copied message")
  eq(core.copiedMessage("Hi"), "Transcript copied, 1 word", "copied message, singular")
  local f, i = core.displayText(segs, 200)
  eq(f, "One. Two. ", "display final part")
  eq(i, "three fo", "display interim part")
  segs = { { interim = "a" }, { final = "B." } }
  f, i = core.displayText(segs, 200)
  eq(f, "", "a final after a pending segment is not yet final in the overlay")
  eq(i, "a B.", "pending interim then later final")
  local long = {}
  for n = 1, 100 do
    long[n] = { final = "word" .. n .. "." }
  end
  long[101] = { interim = "now" }
  f, i = core.displayText(long, 60)
  check(#f + #i <= 60 + 4, "display is bounded")
  check(f:sub(1, 3) == "…", "display tail starts with an ellipsis")
  eq(i, "now", "interim kept whole")
  eq(core.tail("hello", 10), "hello", "short tail")
  eq(core.tail("aaa bbb ccc", 6), "…ccc", "tail at a word")
  eq(core.prompt({ { final = "aaa bbb ccc" } }, 6), "ccc", "prompt tail")
end

-- Misc
eq(core.formatElapsed(3725), "1:02:05", "formatElapsed")
eq(core.parseDfFreeBytes([[
Filesystem    1024-blocks      Used Available Capacity  Mounted on
/dev/disk3s1   971350180 900000000   1500000    99%    /System/Volumes/Data
]]), 1500000 * 1024, "df parse")
eq(core.parseDfFreeBytes("garbage"), nil, "df parse failure")

-- Four-finger tap
do
  local function touches(n, down, dx)
    local t = {}
    for k = 1, n do
      t[k] = { id = k, x = 0.2 * k + (dx or 0), y = 0.5, down = down }
    end
    return t
  end
  local tap = core.newTapDetector()
  check(not tap:feed(0.00, touches(2, true)), "tap: fingers landing")
  check(not tap:feed(0.03, touches(4, true)), "tap: four down")
  check(tap:feed(0.15, touches(4, false)), "tap: four lift quickly -> tap")

  tap = core.newTapDetector()
  tap:feed(0, touches(4, true))
  check(not tap:feed(0.4, touches(4, false)), "tap: held too long")
  check(not tap:feed(0.5, {}), "tap: nothing after")

  tap = core.newTapDetector()
  tap:feed(0, touches(4, true))
  tap:feed(0.05, touches(4, true, 0.1))
  check(not tap:feed(0.1, touches(4, false)), "tap: a swipe is not a tap")

  tap = core.newTapDetector()
  tap:feed(0, touches(3, true))
  check(not tap:feed(0.1, touches(3, false)), "tap: three fingers")
  tap:feed(1, touches(5, true))
  check(not tap:feed(1.1, touches(5, false)), "tap: five fingers")
  tap:feed(2, touches(4, true))
  check(tap:feed(2.1, touches(4, false)), "tap: detector resets between taps")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all dictate-core tests passed")
