{ lib, ... }:

let
  inherit (lib)
    mkEnableOption
    mkOption
    types
    ;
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
  };
}
