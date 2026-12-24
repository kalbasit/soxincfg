# Hammerspoon

`soxincfg.programs.hammerspoon` installs Hammerspoon (Homebrew cask, on
nix-darwin) and writes `~/.hammerspoon/init.lua` from home-manager, with
`extraConfig` for your own Lua. Two optional features:

- `pasteRemote`: a hotkey that copies the files (or image) on the clipboard to
  a host and types their remote paths into the focused window.
- `dictate`: live dictation, below.

## Dictation

Press **Cmd+Opt+Ctrl+V**, talk, press it again to stop. While you talk, the words show
up in a small overlay at the bottom of the screen: white text is final, grey
text is a preview of the phrase you are still saying. When you stop, the whole
text is copied to the clipboard once, at stop, and a notification says
"Transcript copied, N words". Nothing is typed or pasted while you talk, so you
can keep working in any app. The previous clipboard is not restored (a
clipboard history such as Alfred's keeps it). With `dictate.output = "paste"`
the text is pasted into the app that had focus when you started instead, and
your clipboard is restored. If nothing was heard, the clipboard is left alone
and the notification says "Nothing heard".

Enable it in your home-manager configuration:

```nix
soxincfg.programs.hammerspoon = {
  enable = true;
  dictate = {
    enable = true;
    # Optional:
    # language = "en";                         # default "auto"
    # microphones = [ "MacBook Pro Microphone" ]; # default: the system input
    # trackpadTap.enable = true;               # four-finger tap toggles it
    # mods = [ "cmd" "alt" "ctrl" ]; key = "v";
  };
};
```

The first time, macOS asks to give Hammerspoon access to the microphone
(System Settings > Privacy & Security > Microphone). Until you allow it, you
get "Nothing heard". The trackpad tap needs Hammerspoon's Accessibility access,
which it already has if it can send keystrokes.

### Privacy

Everything stays on the Mac. ffmpeg records the microphone, whisper.cpp
transcribes it with a local model, and the two talk over 127.0.0.1 only.
Nothing is uploaded. The audio is never stored as a whole: it is held in
memory a phrase at a time, and each phrase's small WAV file is deleted as soon
as its text is in. The temporary directory (mode 0700, under the per-user
macOS temp dir) is removed at the end of each session. After a crash, it is
cleaned up the next time Hammerspoon loads.

The model (whisper `large-v3-turbo` by default, about 1.6 GB) is fetched by
hash at build time, so nothing is downloaded when you dictate.

### How it works

- One ffmpeg reads the microphone (avfoundation) as 16 kHz mono PCM, in 0.2 s
  chunk files. Hammerspoon reads each chunk, deletes it, and measures its
  loudness every 20 ms.
- The audio is cut into segments at short pauses: at least 0.45 s of silence
  once a segment is at least 2.5 s long, or at the quietest moment near 22 s if
  you never pause. Silence before you speak is dropped as it comes, so long
  pauses cost nothing. The silence level is -40 dBFS, raised automatically
  above a steady noise floor (a fan).
- By default (`dictate.server.alwaysOn`) one `whisper-server` runs all the
  time as a launchd agent on 127.0.0.1:8178 (`dictate.server.port`), with the
  model already loaded, so the first words come out at once; it holds about
  1.75 GB of memory and logs to `~/Library/Logs/whisper-server.log`. Any local
  process can reach it, as with any 127.0.0.1 service.
  With `alwaysOn = false`, the session starts its own server instead:
- A `whisper-server` runs for the length of the session, on a random port on
  127.0.0.1, with the model loaded once (Metal on Apple silicon). Each closed
  segment is sent to it as soon as it closes, with the text before it as
  context. While a segment is still open, its last 10 s are re-sent about
  every 1.5 s for the grey preview. A preview is skipped while a final is
  waiting or any request is running, so a final goes next. The server runs one
  request at a time, so a final that becomes due while a preview is already
  running waits for it (roughly a second or two). Previews do not delay finals
  otherwise.
- On stop, ffmpeg is interrupted and the last segment gets 4 seconds to come
  back from whisper. When it is back, or at the deadline, whichever comes
  first, everything is copied (or pasted): there is no second press. If the
  deadline cut a segment off, its latest preview text is used instead (a
  preview covers at most the last 10 s of that segment, so the start of a long
  one can be missing), and the notification adds "(last few words may be
  missing)" only if nothing at all came back for it. The overlay says "Copying…" meanwhile. A hotkey press or
  tap during that time copies at once.

### Safety stops

- 24 hours: stops and copies, like a normal stop.
- Under 2 GB free disk (checked at start and every minute): stops and copies.
- A microphone that stops delivering audio for 10 s (unplugged, Bluetooth
  drop): stops and copies what was heard.

### If Hammerspoon dies

Quit and reload copy the finished segments to the clipboard (in `clipboard`
mode), plus the preview text of the segment still being spoken, then clean up: the ffmpeg and whisper-server stop and the temp dir
goes. A killed or crashed Hammerspoon cannot copy anything: that text is lost.
If it is not relaunched, its ffmpeg
keeps recording (the microphone stays open) into the temp dir, at about 110 MB
per hour, until its 24 h input limit ends it (up to roughly 2.7 GB). The next
time Hammerspoon loads, it stops that ffmpeg (by the pid in
`hs-dictate-*/ffmpeg.pid`, and by `pkill`) and removes the dir. To stop it
by hand: `pkill -f 'ffmpeg.*hs-dictate-'`.

### Troubleshooting

The Hammerspoon Console (menu bar icon → Console) shows lines starting with
"dictate:": the recording device, whisper-server start-up, request failures and
any error caught inside dictation.

### Options

| Option | Default | |
| --- | --- | --- |
| `dictate.mods`, `dictate.key` | `[ "cmd" "alt" "ctrl" ]`, `"v"` | the hotkey |
| `dictate.model` | large-v3-turbo | any whisper.cpp ggml model file |
| `dictate.language` | `"auto"` | whisper language code |
| `dictate.microphones` | `[ ]` | preferred inputs by name; else the system default |
| `dictate.output` | `"clipboard"` | `"clipboard"` copies the transcript at stop; `"paste"` pastes it into the focused app |
| `dictate.sounds` | `true` | a short sound on start and stop |
| `dictate.trackpadTap.enable` | `false` | four fingers down and up within ~250 ms |
| `dictate.segment.*` | see above | `minSeconds`, `maxSeconds`, `pauseSeconds`, `thresholdDb` |
| `dictate.interimSeconds` | `1.5` | how often the overlay preview refreshes (both modes); `0` turns it off |
| `dictate.ffmpegPackage` | `pkgs.ffmpeg-headless` | the ffmpeg used for recording; `pkgs.ffmpeg` if avfoundation is missing |

### `extraConfig` and `hs.shutdownCallback`

`dictate.start` sets `hs.shutdownCallback` to stop its children on reload or
quit, and `extraConfig` runs after it. If your `extraConfig` sets
`hs.shutdownCallback`, chain the existing one, or the cleanup is lost:

```lua
local previous = hs.shutdownCallback
hs.shutdownCallback = function()
  -- your own cleanup
  if previous then
    previous()
  end
end
```

A three-finger tap is not offered as a trigger: macOS uses it for Look Up.

### Tests

The audio and text logic (`dictate-core.lua`) has no Hammerspoon dependency
and is unit-tested:

```sh
cd modules/programs/hammerspoon
nix shell nixpkgs#lua5_4 -c lua dictate-core-test.lua
```
