{ lib, pkgs, ... }:

let
  inherit (lib)
    literalExpression
    mkEnableOption
    mkOption
    types
    ;

  seconds =
    default: description:
    mkOption {
      type = types.number;
      inherit default description;
    };
in
{
  options.soxincfg.programs.hammerspoon = {
    enable = mkEnableOption "Hammerspoon, the Lua-scriptable macOS automation tool";

    extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Lua appended to ~/.hammerspoon/init.lua.";
    };

    pasteRemote = {
      enable = mkEnableOption ''
        a hotkey that copies the files (or image) on the clipboard to a host
        picked in a prompt, then types their remote paths into the focused
        window
      '';

      host = mkOption {
        type = types.str;
        default = "";
        example = "devbox";
        description = "The host the prompt is pre-filled with; any ssh destination works.";
      };

      remoteDir = mkOption {
        type = types.str;
        default = "/tmp/paste-remote";
        description = "The directory on the host the files are copied to.";
      };

      mods = mkOption {
        type = types.listOf types.str;
        default = [
          "ctrl"
          "cmd"
        ];
        description = "The hotkey's modifiers.";
      };

      key = mkOption {
        type = types.str;
        default = "v";
        description = "The hotkey's key.";
      };

      environment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          SSH_AUTH_SOCK = "/Users/me/.ssh/agent.sock";
        };
        description = "Variables set for ssh and scp, on top of Hammerspoon's environment.";
      };
    };

    dictate = {
      enable = mkEnableOption ''
        live dictation: a hotkey starts recording, the words show up in a small
        overlay as you speak, and the text is copied to the clipboard (or
        pasted into the focused app, see `output`) when you press it again.
        Speech is transcribed on this Mac by whisper.cpp;
        no audio leaves the machine
      '';

      mods = mkOption {
        type = types.listOf types.str;
        default = [
          "cmd"
          "alt"
          "ctrl"
        ];
        description = "The hotkey's modifiers.";
      };

      key = mkOption {
        type = types.str;
        default = "v";
        description = "The hotkey's key.";
      };

      output = mkOption {
        type = types.enum [
          "clipboard"
          "paste"
        ];
        default = "clipboard";
        description = ''
          What happens to the text when dictation stops. `clipboard` copies
          the whole transcript to the clipboard once, at stop, and shows
          "Transcript copied, N words"; nothing is typed or pasted, so the
          keyboard and focus stay yours while you talk. The previous
          clipboard is not restored (a clipboard history keeps it). `paste`
          pastes the text into the app that had focus when you started, then
          restores the previous clipboard.
        '';
      };

      ffmpegPackage = mkOption {
        type = types.package;
        default = pkgs.ffmpeg-headless;
        defaultText = literalExpression "pkgs.ffmpeg-headless";
        example = literalExpression "pkgs.ffmpeg";
        description = ''
          The ffmpeg that records the microphone, through avfoundation. If the
          default build lacks avfoundation input, use `pkgs.ffmpeg`.
        '';
      };

      model = mkOption {
        type = types.path;
        default = pkgs.fetchurl {
          name = "ggml-large-v3-turbo.bin";
          url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin";
          hash = "sha256-H8cPd0046xaZk6w5Huo1fvR8iHV+9y7llDh5t+jivGk=";
        };
        defaultText = literalExpression "ggml-large-v3-turbo.bin, fetched by hash from huggingface.co/ggerganov/whisper.cpp";
        example = literalExpression ''
          pkgs.fetchurl {
            url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.en.bin";
            hash = "sha256-...";
          }
        '';
        description = "The whisper.cpp ggml model file.";
      };

      language = mkOption {
        type = types.str;
        default = "auto";
        example = "en";
        description = "The spoken language, as a whisper language code, or `auto` to detect it.";
      };

      microphones = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "MacBook Pro Microphone"
        ];
        description = ''
          Input devices to record from, by name, in order of preference: the
          first one that is connected is used. When none is (or the list is
          empty), the system default input is used.
        '';
      };

      sounds = mkOption {
        type = types.bool;
        default = true;
        description = "Play a short sound when dictation starts and stops.";
      };

      lateInsert = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            With `output = "clipboard"`: when you stop while the last words are
            still being transcribed, the text so far is copied at once, so you
            can paste and move on. A paste of it (Cmd+V) is noticed, and once
            the rest is in, it is put in right where you pasted, even in a
            window that is no longer in view: through accessibility without
            moving focus, or else by briefly focusing that window. Nothing is
            typed unless that spot is proven to be the same window and text
            field, and never into a password field or while secure input is
            on; otherwise the full text is put on the clipboard. Turn it off
            to only replace the clipboard with the full text.
          '';
        };

        aerospace = mkOption {
          type = types.nullOr types.str;
          default = "/run/current-system/sw/bin/aerospace";
          example = "/opt/homebrew/bin/aerospace";
          description = ''
            The AeroSpace CLI, used to focus a window on another workspace for
            a late insert (and to focus back). If it is null or not there,
            windows are focused through macOS instead.
          '';
        };
      };

      trackpadTap.enable = mkEnableOption ''
        toggling dictation with a four-finger tap on the trackpad (all four
        fingers down and up within about 250 ms, without moving). A
        three-finger tap is not offered: macOS uses it for Look Up
      '';

      segment = {
        minSeconds = seconds 2.5 "A pause only closes a segment once it is this long.";
        maxSeconds = seconds 22 "A segment is cut anyway at this length, at its quietest moment.";
        pauseSeconds = seconds 0.45 "This much silence is a pause that closes a segment.";
        thresholdDb = mkOption {
          type = types.number;
          default = -40;
          description = ''
            Audio quieter than this (dBFS) is silence. A steady noise floor
            above it (a fan) raises it automatically.
          '';
        };
      };

      server = {
        alwaysOn = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Run whisper-server all the time as a launchd agent, so the model
            is already loaded when dictation starts (about 1.75 GB of memory
            with large-v3-turbo). When false, each dictation session starts
            its own server and the first words wait for the model to load.
          '';
        };

        port = mkOption {
          type = types.port;
          default = 8178;
          description = "The always-on server's port, on 127.0.0.1 only.";
        };
      };

      interimSeconds = seconds 1.5 ''
        While a segment is open, it is re-transcribed this often for the grey
        preview text in the overlay (in both output modes). 0 turns previews off.
      '';
    };
  };
}
