{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.soxincfg.services.aerospace;

  # The story manager's binary. It has swm's commands used here.
  storyManagerBin = cfg.storyManager;

  storyList = if cfg.storyList != null then cfg.storyList else "${storyManagerBin} story list";

  # The binary the list runs, which `command -v` must find.
  storyListBin = builtins.head (lib.splitString " " storyList);

  # maktab prints its list on stdout and its errors on stderr; swm prints
  # both on stderr, its errors as lines with spaces.
  storyListIsMaktab = baseNameOf storyListBin == "maktab";
  stderrRedirect = lib.optionalString (!storyListIsMaktab) " 2>&1";
  errorFilter = lib.optionalString (!storyListIsMaktab) " && $1 !~ /[[:space:]]/";

  # The i3 dynamic workspaces, on AeroSpace: pick a workspace among the
  # existing ones and the stories, shown as profile@story, or type a new
  # name to create it. Run as `aerospace-story go|move|summon|rename`.
  storySwitcher = pkgs.writeShellApplication {
    name = "aerospace-story";
    runtimeInputs = [
      config.services.aerospace.package
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnused
    ];
    text = ''
      action="''${1:-}"
      case "$action" in
      go) prompt="Go to workspace" ;;
      move) prompt="Move window to workspace" ;;
      summon) prompt="Summon workspace" ;;
      rename) prompt="Rename workspace to" ;;
      *)
        echo "usage: aerospace-story go|move|summon|rename" >&2
        exit 64
        ;;
      esac

      # AeroSpace runs this with launchd's PATH, so look for the story
      # manager where home-manager and nix-darwin install it.
      PATH="$PATH:/etc/profiles/per-user/$(id -un)/bin:$HOME/.nix-profile/bin:/run/current-system/sw/bin"

      # The story list can be slow, such as over ssh, so the picker shows the
      # list cached by the last run and refreshes it in the background for
      # the next one. Only the first run, without a cache, waits for it. A
      # list that fails or takes longer than 5 seconds, such as one over a
      # stale ssh connection, leaves the cache as it was.
      cache="''${XDG_CACHE_HOME:-$HOME/.cache}/aerospace-story/stories"
      refresh_stories() {
        command -v ${storyListBin} >/dev/null || return 0
        mkdir -p "$(dirname "$cache")"
        local tmp
        tmp="$(mktemp "$cache.XXXXXX")"
        if timeout 5 ${storyList} >"$tmp"${stderrRedirect}; then
          mv -f "$tmp" "$cache"
        else
          rm -f "$tmp"
        fi
      }
      if [[ -f "$cache" ]]; then
        refresh_stories </dev/null >/dev/null 2>&1 &
      else
        refresh_stories || true
      fi

      # The stories, most recently active first, then the other workspaces.
      # A workspace with windows is marked open, a story shows its age. swm
      # prints its lists on stderr, and lines with spaces are its errors;
      # maktab prints its list alone on stdout.
      candidates() {
        local stories=""
        [[ ! -f "$cache" ]] || stories="$(<"$cache")"
        awk -F '\t' \
          -v now="$(date +%s)" \
          -v profile=${lib.escapeShellArg cfg.storyProfile} \
          -v open="$(aerospace list-windows --all --format '%{workspace}')" \
          -v all="$(aerospace list-workspaces --all)" '
          function age(t, d) {
            d = now - t
            if (d < 60) return "now"
            if (d < 3600) return int(d / 60) "m ago"
            if (d < 86400) return int(d / 3600) "h ago"
            return int(d / 86400) "d ago"
          }
          function line(ws, t, note) {
            note = (ws in isopen) ? "● open" : ""
            if (t ~ /^[0-9]+$/) note = note (note ? " · " : "") age(t)
            print ws (note ? "  " note : "")
          }
          BEGIN {
            n = split(open, o, "\n")
            for (i = 1; i <= n; i++) if (o[i] != "") isopen[o[i]] = 1
          }
          NF${errorFilter} && !seen[profile "@" $1]++ { line(profile "@" $1, $2) }
          END {
            n = split(all, a, "\n")
            for (i = 1; i <= n; i++) if (a[i] != "" && !seen[a[i]]++) line(a[i])
          }
        ' <<<"$stories"
      }

      # -m returns the typed text when it matches nothing, which is how a
      # new workspace gets its name. Escape prints nothing. The notes follow
      # two spaces, which a workspace name never holds.
      workspace="$(candidates | ${config.homebrew.prefix}/bin/choose -m -e -p "$prompt" || true)"
      workspace="''${workspace%%  *}"
      [[ -n "$workspace" ]] || exit 0

      # A story's workspace that has no window yet gets a browser, on the
      # story's URL when storyUrl has one, and a terminal. Both land on the
      # focused workspace, this one. The shell reads ZSH_PROFILE and the
      # story from the workspace name, then opens the story's tmux workspace.
      # The terminal uses the Story profile (home-config.nix), whose
      # Cmd-clicked links open in this workspace's Chrome window, or the
      # default profile while that one is missing.
      open_story() {
        [[ "$workspace" == *@* ]] || return 0
        [[ "$(aerospace list-windows --workspace "$workspace" --count)" -eq 0 ]] || return 0

        local -A before=()
        local id
        for id in $(aerospace list-windows --all --format '%{window-id}'); do
          before[$id]=1
        done

        local url=""
        ${lib.optionalString (cfg.storyUrl != null) ''
          url="$(${cfg.storyUrl} "''${workspace#*@}" || true)"
        ''}
        /usr/bin/open -na "Google Chrome" --args --new-window ''${url:+"$url"} || true

        /usr/bin/osascript - "${storyManagerBin} workspace open $(printf %q "''${workspace#*@}")" <<'APPLESCRIPT' || true
      on run argv
        tell application "iTerm"
          try
            set newWindow to (create window with profile "Story")
          on error
            set newWindow to (create window with default profile)
          end try
          tell current session of newWindow to write text (item 1 of argv)
        end tell
      end run
      APPLESCRIPT

        # Launching can focus the app's window on another workspace first,
        # and AeroSpace follows it there, where the new windows then land.
        # Bring the browser's and the terminal's new windows back, waiting
        # up to 10 seconds for both, then go to the story's workspace.
        local app ws found
        for _ in $(seq 50); do
          found=0
          while IFS='|' read -r id app ws; do
            [[ -z "''${before[$id]:-}" ]] || continue
            [[ "$app" == com.google.Chrome || "$app" == com.googlecode.iterm2 ]] || continue
            found=$((found + 1))
            [[ "$ws" == "$workspace" ]] || aerospace move-node-to-workspace --window-id "$id" "$workspace"
          done < <(aerospace list-windows --all --format '%{window-id}|%{app-bundle-id}|%{workspace}')
          ((found < 2)) || break
          sleep 0.2
        done
        aerospace workspace "$workspace"
      }

      case "$action" in
      go)
        aerospace workspace "$workspace"
        open_story
        ;;
      move)
        aerospace move-node-to-workspace --focus-follows-window "$workspace"
        ;;
      summon)
        aerospace summon-workspace "$workspace"
        open_story
        ;;
      rename)
        # AeroSpace cannot rename a workspace: move its windows instead. The
        # old one goes away once empty, unless it is persistent.
        current="$(aerospace list-workspaces --focused)"
        [[ "$workspace" != "$current" ]] || exit 0
        for id in $(aerospace list-windows --workspace "$current" --format '%{window-id}'); do
          aerospace move-node-to-workspace --window-id "$id" "$workspace"
        done
        aerospace workspace "$workspace"
        ;;
      esac
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    services.aerospace = {
      enable = true;
      package = pkgs.aerospace;
      settings = {
        # Config version for compatibility and deprecations
        # Fallback value (if you omit the key): config-version = 1
        config-version = 2;

        # You can use it to add commands that run after AeroSpace startup.
        # Available commands : https://nikitabobko.github.io/AeroSpace/commands
        after-startup-command = [ ];

        # # Start AeroSpace at login
        #         start-at-login = true;

        # Normalizations. See: https://nikitabobko.github.io/AeroSpace/guide#normalization
        enable-normalization-flatten-containers = true;
        enable-normalization-opposite-orientation-for-nested-containers = true;

        # See: https://nikitabobko.github.io/AeroSpace/guide#layouts
        # The 'accordion-padding' specifies the size of accordion padding
        # You can set 0 to disable the padding feature
        accordion-padding = 30;

        # Possible values: tiles|accordion
        default-root-container-layout = "tiles";

        # Possible values: horizontal|vertical|auto
        # 'auto' means: wide monitor (anything wider than high) gets horizontal orientation,
        #               tall monitor (anything higher than wide) gets vertical orientation
        default-root-container-orientation = "auto";

        # Mouse follows focus when focused monitor changes
        # Drop it from your config, if you don't like this behavior
        # See https://nikitabobko.github.io/AeroSpace/guide#on-focus-changed-callbacks
        # See https://nikitabobko.github.io/AeroSpace/commands#move-mouse
        # Fallback value (if you omit the key): on-focused-monitor-changed = []
        on-focused-monitor-changed = [ "move-mouse monitor-lazy-center" ];

        # You can effectively turn off macOS "Hide application" (cmd-h) feature by toggling this flag
        # Useful if you don't use this macOS feature, but accidentally hit cmd-h or cmd-alt-h key
        # Also see: https://nikitabobko.github.io/AeroSpace/goodies#disable-hide-app
        automatically-unhide-macos-hidden-apps = true;

        # List of workspaces that should stay alive even when they contain no windows,
        # even when they are invisible.
        # This config version is only available since 'config-version = 2'
        # Fallback value (if you omit the key): persistent-workspaces = []
        persistent-workspaces = [ ];

        # A callback that runs every time binding mode changes
        # See: https://nikitabobko.github.io/AeroSpace/guide#binding-modes
        # See: https://nikitabobko.github.io/AeroSpace/commands#mode
        on-mode-changed = [ ];

        # Possible values: (qwerty|dvorak|colemak)
        # See https://nikitabobko.github.io/AeroSpace/guide#key-mapping
        key-mapping.preset = "qwerty";

        # Gaps between windows (inner-*) and between monitor edges (outer-*).
        # Possible values:
        # - Constant:     gaps.outer.top = 8
        # - Per monitor:  gaps.outer.top = [{ monitor.main = 16 }, { monitor."some-pattern" = 32 }, 24]
        #                 In this example, 24 is a default value when there is no match.
        #                 Monitor pattern is the same as for 'workspace-to-monitor-force-assignment'.
        #                 See:
        #                 https://nikitabobko.github.io/AeroSpace/guide#assign-workspaces-to-monitors
        gaps.inner = {
          horizontal = 5;
          vertical = 5;
        };

        mode = {
          # 'main' binding mode declaration
          # See: https://nikitabobko.github.io/AeroSpace/guide#binding-modes
          # 'main' binding mode must be always presented
          # Fallback value (if you omit the key): mode.main.binding = {}
          main.binding = {
            # Disable annoying useless hide application
            cmd-h = [ ];
            cmd-alt-h = [ ];

            # See: https://nikitabobko.github.io/AeroSpace/commands#layout
            alt-t = "layout tiles horizontal vertical";
            alt-a = "layout accordion horizontal vertical";

            # See: https://nikitabobko.github.io/AeroSpace/commands#focus
            alt-n = "focus left";
            alt-e = "focus down";
            alt-i = "focus up";
            alt-o = "focus right";

            # See: https://nikitabobko.github.io/AeroSpace/commands#move
            alt-shift-n = "move left";
            alt-shift-e = "move down";
            alt-shift-i = "move up";
            alt-shift-o = "move right";

            # See: https://nikitabobko.github.io/AeroSpace/commands#fullscreen
            alt-s = "fullscreen";

            # See: https://nikitabobko.github.io/AeroSpace/commands#workspace
            alt-z = "workspace 1";
            alt-x = "workspace 2";
            alt-c = "workspace 3";
            alt-v = "workspace 4";
            alt-b = "workspace 5";
            alt-k = "workspace 6";
            alt-m = "workspace 7";
            alt-comma = "workspace 8";
            alt-period = "workspace 9";
            alt-slash = "workspace 10";
            alt-q = "workspace 11";
            alt-w = "workspace 12";
            alt-f = "workspace 13";
            alt-p = "workspace 14";
            alt-g = "workspace 15";
            alt-j = "workspace 16";
            alt-l = "workspace 17";
            alt-u = "workspace 18";
            alt-y = "workspace 19";
            alt-semicolon = "workspace 20";

            # See: https://nikitabobko.github.io/AeroSpace/commands#move-node-to-workspace
            alt-shift-z = "move-node-to-workspace 1";
            alt-shift-x = "move-node-to-workspace 2";
            alt-shift-c = "move-node-to-workspace 3";
            alt-shift-v = "move-node-to-workspace 4";
            alt-shift-b = "move-node-to-workspace 5";
            alt-shift-k = "move-node-to-workspace 6";
            alt-shift-m = "move-node-to-workspace 7";
            alt-shift-comma = "move-node-to-workspace 8";
            alt-shift-period = "move-node-to-workspace 9";
            alt-shift-slash = "move-node-to-workspace 10";
            alt-shift-q = "move-node-to-workspace 11";
            alt-shift-w = "move-node-to-workspace 12";
            alt-shift-f = "move-node-to-workspace 13";
            alt-shift-p = "move-node-to-workspace 14";
            alt-shift-g = "move-node-to-workspace 15";
            alt-shift-j = "move-node-to-workspace 16";
            alt-shift-l = "move-node-to-workspace 17";
            alt-shift-u = "move-node-to-workspace 18";
            alt-shift-y = "move-node-to-workspace 19";
            alt-shift-semicolon = "move-node-to-workspace 20";

            # Story workspaces, picked with choose-gui. See storySwitcher above.
            alt-space = "exec-and-forget ${lib.getExe storySwitcher} go";
            alt-shift-space = "exec-and-forget ${lib.getExe storySwitcher} move";
            alt-ctrl-space = "exec-and-forget ${lib.getExe storySwitcher} summon";
            alt-ctrl-shift-space = "exec-and-forget ${lib.getExe storySwitcher} rename";

            # See: https://nikitabobko.github.io/AeroSpace/commands#workspace-back-and-forth
            alt-tab = "workspace-back-and-forth";

            # See: https://nikitabobko.github.io/AeroSpace/commands#move-workspace-to-monitor
            alt-shift-tab = "move-workspace-to-monitor --wrap-around next";

            # See: https://nikitabobko.github.io/AeroSpace/commands#mode
            alt-r = "mode resize";

            # See: https://nikitabobko.github.io/AeroSpace/commands#mode
            cmd-alt-semicolon = "mode service";
          };

          # 'resize' binding mode declaration.
          # See: https://nikitabobko.github.io/AeroSpace/guide#binding-modes
          resize.binding = {
            n = "resize smart -50";
            o = "resize smart +50";

            # See: https://nikitabobko.github.io/AeroSpace/commands#mode
            enter = "mode main";

            # See: https://nikitabobko.github.io/AeroSpace/commands#mode
            esc = "mode main";
          };

          # 'service' binding mode declaration.
          # See: https://nikitabobko.github.io/AeroSpace/guide#binding-modes
          service.binding = {
            esc = [
              "reload-config"
              "mode main"
            ];

            # reset layout
            r = [
              "flatten-workspace-tree"
              "mode main"
            ];

            # Toggle between floating and tiling layout
            f = [
              "layout floating tiling"
              "mode main"
            ];

            backspace = [
              "close-all-windows-but-current"
              "mode main"
            ];

            alt-shift-n = [
              "join-with left"
              "mode main"
            ];

            alt-shift-e = [
              "join-with down"
              "mode main"
            ];

            alt-shift-i = [
              "join-with up"
              "mode main"
            ];

            alt-shift-o = [
              "join-with right"
              "mode main"
            ];
          };
        };
      };
    };

    system.defaults = {
      # See: https://nikitabobko.github.io/AeroSpace/guide#a-note-on-displays-have-separate-spaces
      spaces.spans-displays = true;

      # See: https://nikitabobko.github.io/AeroSpace/guide#a-note-on-mission-control
      # For some reason, mission control doesn’t like that AeroSpace puts a lot
      # of windows in the bottom right corner of the screen. Mission control
      # shows windows too small even when there is enough space to show them
      # bigger. There is a workaround. You can enable Group windows by
      # application setting. For whatever weird reason, it helps.
      dock.expose-group-apps = true;
    };
  };
}
