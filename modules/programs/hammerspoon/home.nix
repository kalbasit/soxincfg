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

  dictate = lib.generators.toLua { } {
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
    ffmpeg = lib.getExe' cfg.dictate.ffmpegPackage "ffmpeg";
    whisperServer = lib.getExe' pkgs.whisper-cpp "whisper-server";
    curl = lib.getExe pkgs.curl;
  };
in
{
  imports = [ ./options.nix ];

  config = mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isDarwin) {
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
