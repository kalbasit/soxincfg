{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkIf
    optionalString
    ;

  cfg = config.soxincfg.programs.hammerspoon;

  pasteRemote = lib.generators.toLua { } {
    inherit (cfg.pasteRemote)
      host
      remoteDir
      mods
      key
      environment
      ;
    ssh = "${pkgs.openssh}/bin/ssh";
    scp = "${pkgs.openssh}/bin/scp";
  };

  dictate = lib.generators.toLua { } (
    {
      inherit (cfg.dictate)
        mods
        key
        language
        microphones
        sounds
        segment
        interimSeconds
        output
        ;
      model = "${cfg.dictate.model}";
      trackpadTap = cfg.dictate.trackpadTap.enable;
      lateInsert = cfg.dictate.lateInsert.enable;
      ffmpeg = lib.getExe' cfg.dictate.ffmpegPackage "ffmpeg";
      whisperServer = lib.getExe' pkgs.whisper-cpp "whisper-server";
      curl = lib.getExe pkgs.curl;
    }
    // lib.optionalAttrs (cfg.dictate.lateInsert.aerospace != null) {
      inherit (cfg.dictate.lateInsert) aerospace;
    }
    // lib.optionalAttrs cfg.dictate.server.alwaysOn {
      serverUrl = "http://127.0.0.1:${toString cfg.dictate.server.port}";
    }
  );
in
{
  imports = [ ./options.nix ];

  config = mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isDarwin) {
    # One whisper-server for every dictation session, kept running by launchd
    # (restarted if it exits) so the model is loaded before the hotkey.
    launchd.agents.whisper-server = mkIf (cfg.dictate.enable && cfg.dictate.server.alwaysOn) {
      enable = true;
      config = {
        ProgramArguments = [
          (lib.getExe' pkgs.whisper-cpp "whisper-server")
          "--host"
          "127.0.0.1"
          "--port"
          (toString cfg.dictate.server.port)
          "-m"
          "${cfg.dictate.model}"
          "-l"
          cfg.dictate.language
          "-nt"
        ];
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Interactive";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/whisper-server.log";
      };
    };

    home.file = {
      ".hammerspoon/paste-remote.lua" = mkIf cfg.pasteRemote.enable { source = ./paste-remote.lua; };
      ".hammerspoon/dictate.lua" = mkIf cfg.dictate.enable { source = ./dictate.lua; };
      ".hammerspoon/dictate-core.lua" = mkIf cfg.dictate.enable { source = ./dictate-core.lua; };

      ".hammerspoon/init.lua".text = ''
        ${optionalString cfg.pasteRemote.enable ''require("paste-remote").start(${pasteRemote})''}
        ${optionalString cfg.dictate.enable ''require("dictate").start(${dictate})''}
        ${cfg.extraConfig}
      '';
    };
  };
}
