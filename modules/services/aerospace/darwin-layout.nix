{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.soxincfg.services.aerospace;

  # AeroSpace forgets its layout when it restarts, which launchd does each
  # time it crashes, as on a display change, and puts every window on the
  # focused workspace. Save each window's workspace while it runs, and put
  # the windows back when it starts. Window ids last as long as the window,
  # so a restored window is the same one, not a new one with a reused id.
  # Run as `aerospace-layout save|restore`.
  aerospaceLayout = pkgs.writeShellApplication {
    name = "aerospace-layout";
    runtimeInputs = [
      config.services.aerospace.package
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      state="$HOME/Library/Application Support/aerospace-layout"
      layout="$state/windows"
      # The AeroSpace whose windows the layout holds. Saving waits for the
      # restore, else it would save every window on one workspace.
      restored="$state/restored"
      # The layout of the AeroSpace before this one, kept from saving so a
      # restore that missed windows can run again.
      previous="$state/windows.restart"
      mkdir -p "$state"

      # AeroSpace runs the restore and the save on a workspace change as its
      # children, and pgrep skips its own ancestors without -a.
      server() { /usr/bin/pgrep -a -x AeroSpace | head -n 1; }

      case "''${1:-}" in
      save)
        pid="$(server)" || exit 0
        [[ -n "$pid" && "$(cat "$restored" 2>/dev/null)" == "$pid" ]] || exit 0
        {
          aerospace list-workspaces --focused
          aerospace list-windows --all --format '%{window-id}|%{workspace}'
        } >"$layout.tmp"
        mv "$layout.tmp" "$layout"
        ;;
      restore)
        # The command server comes up after the startup commands run.
        for _ in $(seq 50); do
          aerospace list-workspaces --focused >/dev/null 2>&1 && break
          sleep 0.2
        done

        pid="$(server)" || true
        if [[ -f "$layout" && "$(cat "$restored" 2>/dev/null)" != "$pid" ]]; then
          cp -p "$layout" "$previous"
        fi

        # Window ids start over at boot, so a layout from before it is
        # another session's.
        boot="$(/usr/sbin/sysctl -n kern.boottime | sed -E 's/.*sec = ([0-9]+).*/\1/')"
        if [[ -f "$previous" ]] && (($(stat -c %Y "$previous") > boot)); then
          declare -A wanted=()
          {
            read -r focused
            while IFS='|' read -r id ws; do
              wanted[$id]="$ws"
            done
          } <"$previous"

          # AeroSpace finds the windows after its command server is up, so
          # keep placing them until each is placed or none has shown up for
          # 3s; a window closed meanwhile never shows up.
          seen=0
          quiet=0
          for _ in $(seq 60); do
            count=0
            while IFS='|' read -r id ws; do
              count=$((count + 1))
              [[ -n "''${wanted[$id]:-}" ]] || continue
              if [[ "$ws" != "''${wanted[$id]}" ]]; then
                aerospace move-node-to-workspace --window-id "$id" "''${wanted[$id]}" || true
              fi
              unset "wanted[$id]"
            done < <(aerospace list-windows --all --format '%{window-id}|%{workspace}')
            ((''${#wanted[@]})) || break
            if ((count > seen)); then
              seen=$count
              quiet=0
            else
              quiet=$((quiet + 1))
            fi
            ((quiet < 6)) || break
            sleep 0.5
          done
          [[ -z "$focused" ]] || aerospace workspace "$focused" || true
        fi

        server >"$restored" || true
        ;;
      *)
        echo "usage: aerospace-layout save|restore" >&2
        exit 64
        ;;
      esac
    '';
  };
in
{
  config = lib.mkIf (cfg.enable && cfg.restoreLayout) {
    services.aerospace.settings = {
      after-startup-command = [ "exec-and-forget ${lib.getExe aerospaceLayout} restore" ];
      exec-on-workspace-change = [
        (lib.getExe aerospaceLayout)
        "save"
      ];
    };

    # Moving a window to another workspace without following it, or opening
    # one, changes no workspace, so save on a timer too.
    launchd.user.agents.aerospace-layout = {
      command = "${lib.getExe aerospaceLayout} save";
      serviceConfig = {
        StartInterval = 10;
        RunAtLoad = false;
      };
    };
  };
}
