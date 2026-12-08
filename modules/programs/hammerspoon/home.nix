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
in
{
  imports = [ ./options.nix ];

  config = mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isDarwin) {
    home.file = {
      ".hammerspoon/paste-remote.lua" = mkIf cfg.pasteRemote.enable { source = ./paste-remote.lua; };

      ".hammerspoon/init.lua".text = ''
        ${optionalString cfg.pasteRemote.enable ''require("paste-remote").start(${pasteRemote})''}
        ${cfg.extraConfig}
      '';
    };
  };
}
