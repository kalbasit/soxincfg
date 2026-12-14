{ config, lib, ... }:

let
  inherit (lib)
    mkIf
    ;

  cfg = config.soxincfg.programs.iterm2;
in
{
  config = mkIf cfg.enable {
    homebrew = {
      casks = [
        "iterm2"
      ];
    };
  };
}
